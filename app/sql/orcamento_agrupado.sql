-- database: :memory:
-- SQL Agrupado: o ÚNICO SQL de orçamento dos lotes de ESCOLA
-- (orcamento_api_lotes.origem = 'escola').
--
-- Monta o corpo de UM POST /api/v1/orcamento para UM orcamento_api_orcamentos
-- do PCP, que o PageFlow cria com todos os pedidos de um mesmo cliente/
-- vendedor/forma de pagamento, de todas as turmas. Dentro dele, 1 item por item
-- de carrinho E turma: soma as quantidades das unidades que pedem o mesmo item
-- na mesma turma, e o item de turma leva o nome dela no título.
-- Itens sem turma vêm primeiro, depois as turmas pela ordem do nome.
--
-- O que vem PRONTO do PageFlow (aqui só se lê, não se decide):
--   - uma especificação por componente, com papel em três eixos e cor já
--     resolvidos — inclusive a dos componentes SEM arquivo (papelão, guarda),
--     marcados em `pedido_especificacoes.sem_arquivo`;
--   - a gramatura de cada componente em número (`pedido_especificacoes.gramatura`);
--   - o nome do arquivo formatado (pedido_arquivos_pdf.nome_formatado);
--   - o complemento do título nos envios PARCIAIS (:complementos_nome_arquivo);
--   - o preço fechado da Calculadora (:valores_fechados_unitario): o PageFlow
--     decide no envio quais pedidos vão com ele e grava o unitário em
--     orcamento_api_itens.valor_fechado_unitario; aqui só se multiplica pela
--     quantidade e se soma no item;
--   - a parte do frete da Calculadora de cada pedido (:fretes_por_origem): o
--     PageFlow divide o frete do orçamento entre os pedidos e grava em
--     orcamento_api_itens.valor_frete; aqui só se soma no item.
-- O histórico de cada regra está no git log deste arquivo.
--
-- `obs_producao` do item (desde 2026-11-23): um JSON SERIALIZADO EM TEXTO — o
-- campo é string no Wingraph — com os dados do próprio item, uma chave por
-- tabela de origem:
--   {"pedido_formularios": {"id", "nome", "email", "criado_em", "titulo"},
--    "escola_unidades": {"nome"},
--    "escola_turmas": {"nome", "area"},           -- só item de turma
--    "pedido_arquivos_pdf": [{"componente", "arquivo"}, ...]}
-- `escola_unidades` é objeto quando o item é de uma unidade só (todo item de
-- turma) e LISTA de objetos quando o item sem turma junta várias unidades.
-- `pedido_arquivos_pdf` traz um por componente com arquivo (capa, miolo),
-- na ordem dos `componentes`. Substituiu o texto livre (observações + data de
-- entrega + título): a data de entrega do orçamento não entra mais aqui.
--
-- Parâmetros: :pedido_distribuicao_ids (int[]), :id_cliente, :id_vendedor,
-- :id_forma_pagamento, :complementos_nome_arquivo (texto JSON
-- {"<id do pedido>": "complemento"}; NULL sem envio parcial),
-- :valores_fechados_unitario (texto JSON {"<id do pedido>": "12.3400"}; NULL ou
-- sem o id = o pedido vai pela lista de preço do ERP), :fretes_por_origem
-- (texto JSON {"<id do pedido>": "33.33"}; NULL ou sem o id = sem frete).
-- Devolve 1 linha
-- (o orçamento inteiro) ou nenhuma, quando nenhum item pôde ser montado.

WITH parametros AS (
    SELECT
        CAST(:pedido_distribuicao_ids AS int[]) AS pedido_distribuicao_ids,
        CAST(:id_cliente AS int) AS id_cliente,
        CAST(:id_vendedor AS int) AS id_vendedor,
        CAST(:id_forma_pagamento AS text) AS id_forma_pagamento,
        CAST(:complementos_nome_arquivo AS jsonb) AS complementos_nome_arquivo,
        CAST(:valores_fechados_unitario AS jsonb) AS valores_fechados_unitario,
        CAST(:fretes_por_origem AS jsonb) AS fretes_por_origem
),

-- 1 linha por pedido: um item de carrinho entregue a uma unidade/turma.
distribuicoes AS (
    SELECT
        dm.id AS distribuicao_id,
        dm.formulario_id,
        dm.pedido_item_carrinho_id,
        dm.quantidade,
        dm.id_turma,
        dm.unidade_escolar_id
    FROM pedido_distribuicoes dm
    CROSS JOIN parametros p
    WHERE dm.id = ANY(p.pedido_distribuicao_ids)
      AND dm.quantidade > 0
),

-- 1 linha por item do orçamento (item de carrinho × turma). Todos os pedidos do
-- grupo têm os mesmos componentes, então os do primeiro (a referência)
-- descrevem o item inteiro.
itens AS (
    SELECT
        d.pedido_item_carrinho_id,
        d.id_turma,
        MAX(d.formulario_id) AS formulario_id,
        MIN(d.distribuicao_id) AS distribuicao_referencia,
        SUM(d.quantidade) AS quantidade_total,
        array_to_string(array_agg(DISTINCT d.distribuicao_id ORDER BY d.distribuicao_id), ',') AS codigo_externo,
        -- Um item de carrinho é de um formulário só: ou o grupo inteiro é do
        -- envio parcial, ou nenhum pedido dele é.
        UPPER(MAX(NULLIF(TRIM(p.complementos_nome_arquivo ->> d.distribuicao_id::text), ''))) AS complemento_nome_arquivo
    FROM distribuicoes d
    CROSS JOIN parametros p
    GROUP BY d.pedido_item_carrinho_id, d.id_turma
),

-- Componentes do pedido de referência de cada item, de duas fontes:
--   1. os arquivos distribuídos (capa, miolo, folha de rosto);
--   2. as especificações SEM arquivo do mesmo item de carrinho (papelão,
--      guarda). O critério é a marca `sem_arquivo`, não "não tem arquivo":
--      pedidos de jun–ago têm especificações repetidas no carrinho que nunca
--      foram componente.
componentes AS (
    SELECT
        pda.distribuicao_material_id AS distribuicao_id,
        pda.especificacao_form_id,
        pda.arquivo_pdf_id,
        pda.id_componente
    FROM pedido_distribuicao_arquivos pda
    WHERE pda.distribuicao_material_id IN (SELECT distribuicao_referencia FROM itens)

    UNION ALL

    SELECT i.distribuicao_referencia, ef.id, NULL, ef.id_componente
    FROM itens i
    JOIN pedido_especificacoes ef ON ef.pedido_item_carrinho_id = i.pedido_item_carrinho_id
    WHERE ef.sem_arquivo
),

-- 1 linha por (pedido de referência, componente), já nos valores que vão ao
-- ERP. Se o componente vier pelas duas fontes, fica a que tem arquivo.
materiais AS (
    SELECT DISTINCT ON (c.distribuicao_id, COALESCE(c.id_componente, ef.id_componente))
        c.distribuicao_id,
        c.arquivo_pdf_id,
        c.especificacao_form_id,
        COALESCE(c.id_componente, ef.id_componente) AS id_componente,
        ef.id_produto,
        -- Posição do componente no item (Capa, Miolo 1, Miolo 2…); nula em
        -- pedidos anteriores a 2026-10-20.
        ef.ordem_componente,
        COALESCE(bc.is_miolo, FALSE) AS is_miolo,
        bc.descricao AS componente_descricao,
        ap.nome_formatado AS arquivo_nome_formatado,
        ap.paginas,
        ef.id_substrato AS idgruposubstratoimpressao,
        ef.gramatura,
        -- Medida do formato; pedido antigo sem formato cai no texto livre da
        -- especificação.
        ROUND(COALESCE(bf.altura, NULLIF(ef.altura, '')::numeric) / 10, 2) AS altura_cm,
        ROUND(COALESCE(bf.largura, NULLIF(ef.largura, '')::numeric) / 10, 2) AS largura_cm,
        -- A cor da CAPA não vai (a gravada é a do PDF/item: capa colorida de
        -- miolo PB sairia 1/1) e o Bremen usa a do modelo. "Capa + Miolo"
        -- (is_capa E is_miolo) é o PDF inteiro: a cor dele vai.
        CASE WHEN COALESCE(bc.is_miolo, FALSE) OR NOT COALESCE(bc.is_capa, FALSE) THEN ef.corfrente END AS corfrente,
        CASE WHEN COALESCE(bc.is_miolo, FALSE) OR NOT COALESCE(bc.is_capa, FALSE) THEN ef.corverso END AS corverso
    FROM componentes c
    JOIN pedido_especificacoes ef ON ef.id = c.especificacao_form_id
    LEFT JOIN pedido_arquivos_pdf ap ON ap.id = c.arquivo_pdf_id
    LEFT JOIN bremen_componentes bc ON bc.id_componente = COALESCE(c.id_componente, ef.id_componente)
    LEFT JOIN bremen_formato_papel bf ON bf.id = ef.id_formato
    -- Produto fora do catálogo Bremen não monta (payload.py acusa o pedido).
    WHERE EXISTS (SELECT 1 FROM bremen_itens bi WHERE bi.id_produto = ef.id_produto)
    ORDER BY
        c.distribuicao_id,
        COALESCE(c.id_componente, ef.id_componente),
        (c.arquivo_pdf_id IS NULL),
        c.arquivo_pdf_id
),

-- O que o item tira dos seus componentes: o produto, a especificação das
-- perguntas e tarefas GERAIS e o nome do arquivo do título. Os dois últimos vêm
-- do PRIMEIRO miolo pela ordem do item (pedido antigo, sem ordem: pelo id).
resumo_item AS (
    SELECT
        m.distribuicao_id,
        MAX(m.id_produto) AS id_produto,
        COALESCE(
            (ARRAY_AGG(m.especificacao_form_id ORDER BY m.ordem_componente NULLS LAST, m.id_componente)
                FILTER (WHERE m.is_miolo))[1],
            -- Sem miolo, uma com arquivo: papelão/guarda não têm as perguntas gerais.
            MAX(m.especificacao_form_id) FILTER (WHERE m.arquivo_pdf_id IS NOT NULL),
            MAX(m.especificacao_form_id)
        ) AS especificacao_id_geral,
        COALESCE(
            (ARRAY_AGG(m.arquivo_nome_formatado ORDER BY m.ordem_componente NULLS LAST, m.id_componente)
                FILTER (WHERE m.is_miolo AND m.arquivo_nome_formatado IS NOT NULL))[1],
            MAX(m.arquivo_nome_formatado)
        ) AS nome_arquivo
    FROM materiais m
    GROUP BY m.distribuicao_id
),

-- Preço fechado da Calculadora, já decidido pelo PageFlow por pedido
-- (:valores_fechados_unitario). O item vai com ele só se TODOS os pedidos do
-- item o têm; basta um sem para o item inteiro ir pela lista. É o TOTAL da
-- linha, não o unitário (conferido no retorno do ERP em 2026-10-30).
precos_fechados AS (
    SELECT
        d.pedido_item_carrinho_id,
        d.id_turma,
        SUM((p.valores_fechados_unitario ->> d.distribuicao_id::text)::numeric * d.quantidade) AS valor_total_fechado
    FROM distribuicoes d
    CROSS JOIN parametros p
    GROUP BY d.pedido_item_carrinho_id, d.id_turma
    HAVING BOOL_AND(p.valores_fechados_unitario ->> d.distribuicao_id::text IS NOT NULL)
),

-- Frete da Calculadora por item: a soma das partes dos pedidos do item
-- (:fretes_por_origem, já dividida pelo PageFlow). Vai em `valor_frete`, que o
-- Bremen trata como o frete da LINHA (não da unidade) e soma ao total; com
-- preço fechado o `valor_total_final` já tem de incluí-lo, porque o Bremen o
-- desconta de lá (conferido na API de teste em 2026-12-01).
fretes_item AS (
    SELECT
        d.pedido_item_carrinho_id,
        d.id_turma,
        SUM((p.fretes_por_origem ->> d.distribuicao_id::text)::numeric) AS valor_frete
    FROM distribuicoes d
    CROSS JOIN parametros p
    WHERE p.fretes_por_origem ->> d.distribuicao_id::text IS NOT NULL
    GROUP BY d.pedido_item_carrinho_id, d.id_turma
),

-- Unidades de cada item, para o `obs_producao`. Item de turma tem uma só (a
-- turma é de uma unidade); item sem turma junta as unidades que pediram.
unidades_item AS (
    SELECT
        d.pedido_item_carrinho_id,
        d.id_turma,
        COUNT(*) AS quantidade_unidades,
        json_agg(json_build_object('nome', u.nome) ORDER BY u.nome, u.id) AS unidades
    FROM (SELECT DISTINCT pedido_item_carrinho_id, id_turma, unidade_escolar_id FROM distribuicoes) d
    JOIN escola_unidades u ON u.id = d.unidade_escolar_id
    GROUP BY d.pedido_item_carrinho_id, d.id_turma
),

-- O item pronto para o JSON: cabeçalho, título e o `obs_producao`.
itens_produto AS (
    SELECT
        i.id_turma,
        i.distribuicao_referencia,
        i.quantidade_total,
        i.codigo_externo,
        r.id_produto,
        r.especificacao_id_geral,
        pf.valor_total_fechado,
        fi.valor_frete,
        t.nome AS nome_turma,
        -- Padrão único com orcamento_integracao.sql (2026-12-08), em MAIÚSCULAS:
        -- "CATEGORIA | TURMA | NOME - COMPLEMENTO | #form"; sem turma, sem o
        -- segmento; sem nome de arquivo, "PRODUTO <id>". A categoria é SÓ a
        -- `categoria_recopi` da categoria do produto (decisão do usuário): vazia,
        -- o segmento sai do título. CONCAT_WS pula segmento nulo.
        UPPER(CONCAT_WS(
            ' | ',
            NULLIF(TRIM(cat.categoria_recopi), ''),
            CASE WHEN i.id_turma IS NOT NULL THEN NULLIF(TRIM(t.nome), '') END,
            COALESCE(r.nome_arquivo, 'Produto ' || r.id_produto) || s.sufixo,
            '(#' || form.id || ')'
        )) AS titulo,
        -- Texto, não objeto: o Wingraph declara `obs_producao` como string.
        json_strip_nulls(json_build_object(
            'pedido_formularios', json_build_object(
                'id', form.id,
                'nome', form.nome,
                'email', form.email,
                'criado_em', form.criado_em,
                'titulo', form.titulo
            ),
            'escola_unidades', CASE WHEN ui.quantidade_unidades = 1 THEN ui.unidades -> 0 ELSE ui.unidades END,
            'escola_turmas', CASE WHEN t.id IS NOT NULL THEN json_build_object('nome', t.nome, 'area', t.area) END,
            'pedido_arquivos_pdf', (
                SELECT json_agg(
                    json_build_object('componente', m.componente_descricao, 'arquivo', ap.arquivo)
                    ORDER BY m.ordem_componente NULLS LAST, m.is_miolo, m.id_componente, m.arquivo_pdf_id
                )
                FROM materiais m
                JOIN pedido_arquivos_pdf ap ON ap.id = m.arquivo_pdf_id
                WHERE m.distribuicao_id = i.distribuicao_referencia
            )
        ))::text AS obs_producao
    FROM itens i
    CROSS JOIN LATERAL (SELECT COALESCE(' - ' || i.complemento_nome_arquivo, '') AS sufixo) s
    JOIN resumo_item r ON r.distribuicao_id = i.distribuicao_referencia
    JOIN pedido_formularios form ON form.id = i.formulario_id
    LEFT JOIN escola_turmas t ON t.id = i.id_turma
    LEFT JOIN bremen_itens bi ON bi.id_produto = r.id_produto
    LEFT JOIN bremen_itens_categoria cat ON cat.id = bi.id_categoria
    LEFT JOIN unidades_item ui
        ON ui.pedido_item_carrinho_id = i.pedido_item_carrinho_id
       AND ui.id_turma IS NOT DISTINCT FROM i.id_turma
    LEFT JOIN precos_fechados pf
        ON pf.pedido_item_carrinho_id = i.pedido_item_carrinho_id
       AND pf.id_turma IS NOT DISTINCT FROM i.id_turma
    LEFT JOIN fretes_item fi
        ON fi.pedido_item_carrinho_id = i.pedido_item_carrinho_id
       AND fi.id_turma IS NOT DISTINCT FROM i.id_turma
),

-- Resposta de cada pergunta (de componente ou geral) nas especificações usadas.
respostas AS (
    SELECT DISTINCT ON (pr.especificacao_id, bp.id)
        pr.especificacao_id,
        bp.id_componente,
        bp.id_geral,
        bp.id_pergunta,
        bp.nome AS pergunta,
        bp.tipo,
        br.descricao_opcao AS resposta
    FROM pedido_pergunta_resposta pr
    JOIN bremen_perguntas bp ON bp.id = pr.pergunta_id
    JOIN bremen_respostas br ON br.id = pr.resposta_id
    WHERE br.valor IS NOT NULL
      AND pr.especificacao_id IN (
          SELECT especificacao_form_id FROM materiais
          UNION
          SELECT especificacao_id_geral FROM resumo_item
      )
    ORDER BY pr.especificacao_id, bp.id, pr.id
),

-- Tarefas de cada especificação. Só as EXTRAS (pedidas no formulário) vão ao
-- ERP — o Bremen completa o resto pelo modelo —, a não ser que a tela de
-- Configurações ligue `tarefas.enviar_obrigatorias_erp`; aí as obrigatórias
-- (vínculo item × componente) também vão. Lida a cada envio.
tarefas AS (
    SELECT
        bet.especificacao_id,
        bt.id_tarefa,
        bt.descricao,
        bt.id_componente IS TRUE AS de_componente,
        bt.id_geral IS TRUE AS geral
    FROM pedido_especificacoes_tarefas bet
    JOIN bremen_tarefas bt ON bt.id = bet.tarefa_id
    WHERE (
            bet.origem = 'extra'
            OR EXISTS (
                SELECT 1 FROM configuracao_sistema
                 WHERE chave = 'tarefas.enviar_obrigatorias_erp'
                   AND LOWER(TRIM(valor)) = 'true'
            )
          )
      AND bet.especificacao_id IN (
          SELECT especificacao_form_id FROM materiais
          UNION
          SELECT especificacao_id_geral FROM resumo_item
      )
)

SELECT json_strip_nulls(json_build_object(
    'data', json_build_object(
        'id_cliente', p.id_cliente,
        'id_vendedor', p.id_vendedor,
        'id_forma_pagamento', p.id_forma_pagamento,
        'itens', COALESCE(
            json_agg(
                json_build_object(
                    'id_produto', ip.id_produto,
                    'titulo', ip.titulo,
                    'codigo_externo', ip.codigo_externo,
                    'obs_producao', ip.obs_producao,
                    'quantidade', ip.quantidade_total,
                    -- Com preço fechado, vai ele e a lista do ERP não é usada.
                    'usar_listapreco', CASE WHEN ip.valor_total_fechado IS NULL THEN 1 ELSE 0 END,
                    -- Com preço fechado, o total da linha JÁ COM o frete.
                    'valor_total_final', ip.valor_total_fechado + COALESCE(ip.valor_frete, 0),
                    'valor_frete', ip.valor_frete,
                    'manter_estrutura_mod_produto', 1,
                    -- Um componente, um objeto, da especificação DELE. Chave nula
                    -- some no json_strip_nulls e o Bremen completa pelo modelo
                    -- (`manter_estrutura_mod_produto`) — p.ex. as páginas de
                    -- componente sem arquivo.
                    'componentes', COALESCE((
                        SELECT json_agg(
                            json_build_object(
                                'id', mat.id_componente,
                                'descricao', mat.componente_descricao,
                                'altura', mat.altura_cm,
                                'largura', mat.largura_cm,
                                'quantidade_paginas', mat.paginas,
                                'idgruposubstratoimpressao', mat.idgruposubstratoimpressao,
                                'gramaturasubstratoimpressao', mat.gramatura,
                                'corfrente', mat.corfrente,
                                'corverso', mat.corverso,
                                'perguntas_componente', COALESCE((
                                    SELECT json_agg(
                                        json_build_object(
                                            'id_pergunta', r.id_pergunta,
                                            'pergunta', r.pergunta,
                                            'tipo', r.tipo,
                                            'resposta', r.resposta
                                        )
                                        ORDER BY r.id_pergunta
                                    )
                                    FROM respostas r
                                    WHERE r.especificacao_id = mat.especificacao_form_id
                                      AND r.id_componente = mat.id_componente
                                ), '[]'::json),
                                'tarefas_componente', COALESCE((
                                    SELECT json_agg(json_build_object('id', t.id_tarefa, 'descricao', t.descricao) ORDER BY t.id_tarefa)
                                    FROM (
                                        SELECT DISTINCT id_tarefa, descricao FROM tarefas
                                         WHERE especificacao_id = mat.especificacao_form_id AND de_componente
                                    ) t
                                ), '[]'::json)
                            )
                            -- Na ordem do item (Capa, Miolo 1, Miolo 2…). Pedido
                            -- antigo, sem ordem: o que não é miolo antes do miolo.
                            ORDER BY mat.ordem_componente NULLS LAST, mat.is_miolo, mat.id_componente, mat.arquivo_pdf_id
                        )
                        FROM materiais mat
                        WHERE mat.distribuicao_id = ip.distribuicao_referencia
                    ), '[]'::json),
                    'perguntas_gerais', COALESCE((
                        SELECT json_agg(
                            json_build_object(
                                'tipo', r.tipo,
                                'pergunta', r.pergunta,
                                'resposta', r.resposta,
                                'id_pergunta', r.id_pergunta
                            )
                            ORDER BY r.id_pergunta
                        )
                        FROM respostas r
                        WHERE r.especificacao_id = ip.especificacao_id_geral
                          AND r.id_geral = ip.id_produto
                    ), '[]'::json),
                    'tarefas_gerais', COALESCE((
                        SELECT json_agg(json_build_object('id', t.id_tarefa, 'descricao', t.descricao) ORDER BY t.id_tarefa)
                        FROM (
                            SELECT DISTINCT id_tarefa, descricao FROM tarefas
                             WHERE especificacao_id = ip.especificacao_id_geral AND geral
                        ) t
                    ), '[]'::json)
                )
                -- Sem turma primeiro; depois as turmas pelo nome, cada uma com
                -- os itens juntos.
                ORDER BY ip.id_turma IS NOT NULL, ip.nome_turma, ip.id_turma, ip.distribuicao_referencia
            ), '[]'::json
        )
    )
)) AS payload
FROM itens_produto ip
CROSS JOIN parametros p
GROUP BY p.id_cliente, p.id_vendedor, p.id_forma_pagamento;
