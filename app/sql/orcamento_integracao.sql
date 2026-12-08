-- Orçamento de pedidos de INTEGRAÇÃO (orcamento_api_lotes.origem = 'integracao').
--
-- Monta o corpo de UM POST /api/v1/orcamento para UM orcamento_api_orcamentos
-- do PCP — que o PageFlow já criou com os produtos de UM integra_pedidos
-- (1 orçamento por pedido do parceiro). Irmão de orcamento_agrupado.sql, o
-- SQL Agrupado, que faz o mesmo para pedidos de escola.
--
-- Diferenças para o SQL de escola:
--   - A origem do item é `integra_pedido_produtos`, não `pedido_distribuicoes`.
--     Cada produto do pedido vira UM item do orçamento.
--   - A estrutura (componentes, perguntas, tarefas) vem do CATÁLOGO VIVO
--     (`catalogo_bremen_modelos` e filhas), não da especificação do pedido.
--     `integra_pedido_produtos.catalogo_bremen_modelo_snapshot_id` existe no
--     banco mas está vazio e não é lido aqui: mudar o modelo no catálogo muda
--     o que se manda ao ERP nos envios seguintes. Decisão do usuário (2026-09-22).
--   - Papel: o pedido de integração não tem especificação própria. O catálogo
--     já guarda o papel em três eixos por componente (id_tipo_papel_padrao,
--     id_gramatura_padrao, id_substrato), mas este SQL NÃO o manda ao ERP, de
--     propósito: o Bremen completa pela estrutura do modelo de produto
--     (`manter_estrutura_mod_produto`), e o catálogo ainda grava papel
--     HERDADO do miolo em componente que não é impresso (Papelão e Guarda dos
--     Uma Penca saem como Offset A4 Branco 75 g — o Papelão já tem vínculo
--     próprio no cadastro, mas os modelos foram salvos antes). Mandar isso
--     trocaria o material de verdade do componente. Antes de mandar, revisar
--     esses modelos em /admin/catalogos-bremen; o recorte pronto está em
--     BACKEND_PAGEFLOW/docs/papel-tres-eixos-deskflow.md, seção 6.
--     (Diferente do SQL de escola: lá cada componente, papelão e guarda
--     inclusive, tem especificação própria resolvida pelo cadastro NO MOMENTO
--     do pedido — o papelão de um pedido novo sai como Papelão Imune.)
--
-- Base: o SQL manual que o usuário já rodava para estes pedidos, com as
-- correções pedidas:
--   (a) cada item leva `codigo_externo` = integra_pedido_produtos.id::text —
--       é por ele que o PageFlow liga o retorno do ERP a cada produto
--       (services/Pcp/pcpItemRetornoService.js);
--   (b) `pedido_ids` saiu: não faz parte do corpo que o Wingraph aceita;
--   (c) `tarefas_componente` e `tarefas_gerais` saem como { id, descricao },
--       com `bremen_tarefas.descricao` — o mesmo formato e a mesma coluna dos
--       SQL de escola (a versão manual usava `descricao_pf`, que é o rótulo
--       de tela do PageFlow, e `id_tarefa`/`descricao`/`descricao_pf` no
--       componente);
--   (d) capa e miolo são decididos por `bremen_componentes.is_capa/is_miolo`,
--       não por LIKE na descrição;
--   (e) `altura`/`largura` vão como estão em
--       `catalogo_bremen_modelo_componentes.altura_padrao/largura_padrao`, que
--       estão em CENTÍMETROS (ao contrário do SQL de escola, que lê
--       milímetros de bremen_formato_papel e por isso dividem por 10). Com o
--       papel em três eixos o PageFlow calcula essas medidas do formato do
--       modelo (`catalogo_bremen_modelos.id_formato`), sempre em cm e iguais
--       em todos os componentes; os modelos antigos que estavam em mm (1, 2
--       e 3) foram convertidos. Modelo sem formato (4, 6, 15) segue com as
--       medidas digitadas de antes — e o 4 e o 6 ainda estão em mm (230×146,
--       210×197), sairiam 10x maiores: corrigir o cadastro, não o SQL;
--   (f) sem `identifier` e sem cabeçalho fixo: `identifier` é posto pelo
--       payload.py e cliente/vendedor/forma vêm da requisição do PCP.
--
-- `obs_producao` do item (desde 2026-12-08): um JSON SERIALIZADO EM TEXTO — o
-- campo é string no Wingraph — no mesmo padrão do orcamento_agrupado.sql, uma
-- chave por tabela de origem (chave nula é omitida):
--   {"integra_pedidos": {"id", "numero_pedido", "nome_cliente", "descricao"},
--    "integra_pedido_produtos": {"id", "nome", "sku", "descricao", "quantidade"},
--    "catalogo_bremen_modelos": {"id", "nome"},
--    "bremen_itens_categoria": {"categoria_recopi"}}
-- Substituiu o texto livre (descrição do pedido + data de entrega + descrição
-- do produto): a data de entrega não entra mais aqui. Ela era só informativa —
-- a data do item no ERP é `orcamento_api_orcamentos.data_saida`, que vai na
-- APROVAÇÃO, montada pelo PageFlow. O parâmetro :data_entrega continua
-- declarado porque o payload.py sempre o manda.
--
-- Parâmetros: :integra_pedido_produto_ids (int[]), :id_cliente, :id_vendedor,
-- :id_forma_pagamento, :data_entrega (texto 'DD/MM/YYYY' do orçamento, vindo
-- do claim — ver repositorios/fila.py). Devolve 1 linha (o serviço confere).

WITH parametros AS (
    SELECT
        CAST(:integra_pedido_produto_ids AS int[]) AS produto_ids,
        CAST(:id_cliente AS int) AS id_cliente,
        CAST(:id_vendedor AS int) AS id_vendedor,
        CAST(:id_forma_pagamento AS text) AS id_forma_pagamento,
        CAST(:data_entrega AS text) AS data_entrega
),

-- Produtos deste orçamento, já com o pedido e o modelo do catálogo.
produtos AS (
    SELECT
        ipp.id AS produto_id,
        ipp.nome AS produto_nome,
        ipp.quantidade,
        ipp.arquivo_pdf_quantidade_paginas,
        ip.id AS pedido_id,
        ip.numero_pedido,
        -- Texto, não objeto: o Wingraph declara `obs_producao` como string.
        json_strip_nulls(json_build_object(
            'integra_pedidos', json_build_object(
                'id', ip.id,
                'numero_pedido', ip.numero_pedido,
                'nome_cliente', ip.nome_cliente,
                'descricao', NULLIF(ip.descricao, '')
            ),
            'integra_pedido_produtos', json_build_object(
                'id', ipp.id,
                'nome', ipp.nome,
                'sku', ipp.sku,
                'descricao', NULLIF(ipp.descricao, ''),
                'quantidade', ipp.quantidade
            ),
            'catalogo_bremen_modelos', json_build_object(
                'id', cbm.id,
                'nome', cbm.nome
            ),
            'bremen_itens_categoria', json_build_object(
                'categoria_recopi', NULLIF(TRIM(cat.categoria_recopi), '')
            )
        ))::text AS obs_producao,
        cbm.id AS modelo_id,
        cbm.nome AS modelo_nome,
        cbm.id_produto,
        -- Categoria do título: SÓ `categoria_recopi`; vazia, sai do título.
        NULLIF(TRIM(cat.categoria_recopi), '') AS categoria
    FROM integra_pedido_produtos ipp
    CROSS JOIN parametros p
    JOIN integra_pedidos ip
        ON ip.id = ipp.pedido_id
    JOIN catalogo_bremen_modelos cbm
        ON cbm.id = ipp.catalogo_bremen_modelo_id
    LEFT JOIN bremen_itens bi
        ON bi.id_produto = cbm.id_produto
    LEFT JOIN bremen_itens_categoria cat
        ON cat.id = bi.id_categoria
    WHERE ipp.id = ANY (p.produto_ids)
),

-- Respostas de escopo COMPONENTE do modelo (modelo_componente_id preenchido).
perguntas_componente AS (
    SELECT
        cbmr.modelo_componente_id,
        json_agg(
            json_strip_nulls(
                json_build_object(
                    'id_pergunta', bp.id_pergunta,
                    'pergunta', bp.nome,
                    'tipo', bp.tipo,
                    'resposta', COALESCE(cbmr.valor_texto, br.descricao_opcao, br.valor)
                )
            )
            ORDER BY bp.id_pergunta
        ) AS perguntas
    FROM catalogo_bremen_modelo_respostas cbmr
    JOIN bremen_perguntas bp
        ON bp.id = cbmr.pergunta_id
    LEFT JOIN bremen_respostas br
        ON br.id = cbmr.resposta_id
    WHERE cbmr.modelo_componente_id IS NOT NULL
    GROUP BY cbmr.modelo_componente_id
),

-- Tarefas de escopo COMPONENTE. Formato { id, descricao }, igual aos SQLs
-- de escola (correção (c)).
tarefas_componente AS (
    SELECT
        cbmt.modelo_componente_id,
        json_agg(
            json_strip_nulls(
                json_build_object(
                    'id', bt.id_tarefa,
                    'descricao', bt.descricao
                )
            )
            ORDER BY cbmt.ordem
        ) AS tarefas
    FROM catalogo_bremen_modelo_tarefas cbmt
    JOIN bremen_tarefas bt
        ON bt.id = cbmt.tarefa_id
    WHERE cbmt.modelo_componente_id IS NOT NULL
    GROUP BY cbmt.modelo_componente_id
),

-- Respostas de escopo GERAL do modelo (modelo_componente_id nulo).
perguntas_gerais AS (
    SELECT
        cbmr.modelo_id,
        json_agg(
            json_strip_nulls(
                json_build_object(
                    'id_pergunta', bp.id_pergunta,
                    'pergunta', bp.nome,
                    'tipo', bp.tipo,
                    'resposta', COALESCE(cbmr.valor_texto, br.descricao_opcao, br.valor)
                )
            )
            ORDER BY bp.id_pergunta
        ) AS perguntas
    FROM catalogo_bremen_modelo_respostas cbmr
    JOIN bremen_perguntas bp
        ON bp.id = cbmr.pergunta_id
    LEFT JOIN bremen_respostas br
        ON br.id = cbmr.resposta_id
    WHERE cbmr.modelo_componente_id IS NULL
    GROUP BY cbmr.modelo_id
),

tarefas_gerais AS (
    SELECT
        cbmt.modelo_id,
        json_agg(
            json_strip_nulls(
                json_build_object(
                    'id', bt.id_tarefa,
                    'descricao', bt.descricao
                )
            )
            ORDER BY cbmt.ordem
        ) AS tarefas
    FROM catalogo_bremen_modelo_tarefas cbmt
    JOIN bremen_tarefas bt
        ON bt.id = cbmt.tarefa_id
    WHERE cbmt.modelo_componente_id IS NULL
    GROUP BY cbmt.modelo_id
),

itens AS (
    SELECT
        pr.produto_id,
        json_strip_nulls(
            json_build_object(
                'id_produto', pr.id_produto,
                -- Padrão único com orcamento_agrupado.sql (2026-12-08), em MAIÚSCULAS:
                -- "CATEGORIA | PRODUTO | MODELO | #INT-<integra_pedidos.id>".
                'titulo', UPPER(CONCAT_WS(' | ', pr.categoria_recopi, pr.produto_nome, pr.modelo_nome, '(#' || pr.pedido_id  || ')')),
                -- (a) É por este campo que o retorno do ERP volta a cada produto.
                'codigo_externo', pr.produto_id::text,
                'usar_listapreco', 1,
                'manter_estrutura_mod_produto', 1,
                'quantidade', pr.quantidade,
                'obs_producao', pr.obs_producao,
                'arquivo_pdf_quantidade_paginas', pr.arquivo_pdf_quantidade_paginas,
                'componentes', COALESCE(c.componentes, '[]'::json),
                'perguntas_gerais', COALESCE(pg.perguntas, '[]'::json),
                'tarefas_gerais', COALESCE(tg.tarefas, '[]'::json)
            )
        ) AS item_json
    FROM produtos pr
    LEFT JOIN LATERAL (
        SELECT
            json_agg(
                json_strip_nulls(
                    json_build_object(
                        'id', cbmc.id_componente,
                        'descricao', bc.descricao,
                        -- (e) catálogo já guarda em cm: nada de dividir por 10.
                        'altura', cbmc.altura_padrao,
                        'largura', cbmc.largura_padrao,
                        'corfrente', cbmc.corfrente,
                        'corverso', cbmc.corverso,
                        'gramaturasubstratoimpressao', bg.gramatura,
                        'idgruposubstratoimpressao', cbmc.id_substrato,
                        -- (d) capa/miolo pelas flags do componente Bremen.
                        -- Capa = 2 páginas (frente e verso); miolo = as páginas
                        -- do PDF que o parceiro informou. Componente que não é
                        -- nem um nem outro cai no padrão do modelo (ou nada).
                        'quantidade_paginas',
                            CASE
                                WHEN bc.is_capa THEN 2
                                WHEN bc.is_miolo THEN pr.arquivo_pdf_quantidade_paginas
                                ELSE cbmc.quantidade_paginas_padrao
                            END,
                        'perguntas_componente', COALESCE(pc.perguntas, '[]'::json),
                        'tarefas_componente', COALESCE(tc.tarefas, '[]'::json)
                    )
                )
                -- Miolo antes da capa, como no SQL de escola.
                ORDER BY COALESCE(bc.is_capa, FALSE), cbmc.ordem, cbmc.id
            ) AS componentes
        FROM catalogo_bremen_modelo_componentes cbmc
        LEFT JOIN bremen_componentes bc
            ON bc.id_componente = cbmc.id_componente
        LEFT JOIN perguntas_componente pc
            ON pc.modelo_componente_id = cbmc.id
        LEFT JOIN tarefas_componente tc
            ON tc.modelo_componente_id = cbmc.id
        LEFT JOIN bremen_gramatura bg
            ON bg.id = cbmc.id_gramatura_padrao
        WHERE cbmc.modelo_id = pr.modelo_id
          AND cbmc.ativo = TRUE
    ) c ON TRUE
    LEFT JOIN perguntas_gerais pg
        ON pg.modelo_id = pr.modelo_id
    LEFT JOIN tarefas_gerais tg
        ON tg.modelo_id = pr.modelo_id
)

-- (b) sem `pedido_ids`; (f) sem `identifier` — o payload.py o acrescenta.
SELECT json_strip_nulls(
    json_build_object(
        'data',
        json_build_object(
            'id_cliente', p.id_cliente,
            'id_vendedor', p.id_vendedor,
            'id_forma_pagamento', p.id_forma_pagamento,
            'itens', COALESCE(
                (SELECT json_agg(item_json ORDER BY produto_id) FROM itens),
                '[]'::json
            )
        )
    )
) AS payload
FROM parametros p;
