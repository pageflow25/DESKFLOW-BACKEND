"""Consumo de lotes de INTEGRAÇÃO (orcamento_api_lotes.origem = 'integracao').

Cobre o que muda no DeskFlow quando o orçamento não vem de pedidos de escola:
a escolha do SQL, o parâmetro de ids, a conferência do `codigo_externo` contra
os produtos do parceiro, e o download dos arquivos (URLs no próprio produto,
pasta por integração/pedido, linha de downloads_bremen no lado certo do arco).
"""

import os
import tempfile
import unittest
from types import SimpleNamespace

from app.repositorios.pcp import (
    ORIGEM_ESCOLA,
    ORIGEM_INTEGRACAO,
    OrcamentoReivindicado,
)
from app.servicos.pcp import payload as modulo_payload
from app.servicos.pcp.download_arquivos import baixar_arquivos_das_ops, chave_arquivo
from app.servicos.pcp.payload import (
    ARQUIVO_AGRUPADO,
    ARQUIVO_INTEGRACAO,
    PARAMETRO_IDS_ESCOLA,
    PARAMETRO_IDS_INTEGRACAO,
    PayloadIncompleto,
    _arquivo_e_parametro,
    montar_payload_orcamento,
)


def orcamento_integracao(**campos):
    base = dict(
        id=700, requisicao_id=300, lote_id=5, modo_envio="assincrono", url_webhook="https://pf/x",
        cliente_id=3407, vendedor_id=2153, forma_pagamento=1,
        pedido_distribuicao_ids=[], origem=ORIGEM_INTEGRACAO,
        integra_pedido_produto_ids=[9001, 9002],
        data_entrega="01/12/2026",
    )
    base.update(campos)
    return OrcamentoReivindicado(**base)


def orcamento_agrupado(**campos):
    base = dict(
        id=700, requisicao_id=300, lote_id=5, modo_envio="assincrono", url_webhook="https://pf/x",
        cliente_id=501, vendedor_id=7, forma_pagamento=11,
        pedido_distribuicao_ids=[1, 2],
    )
    base.update(campos)
    return OrcamentoReivindicado(**base)


class ConexaoFalsa:
    def __init__(self, linhas):
        self.linhas = linhas
        self.parametros = None
        self.consulta = None

    def execute(self, consulta, parametros):
        self.consulta = consulta
        self.parametros = parametros
        linhas = self.linhas
        return SimpleNamespace(scalars=lambda: SimpleNamespace(all=lambda: linhas))


def corpo_sql(*codigos):
    return {"data": {
        "id_cliente": 3407, "id_vendedor": 2153, "id_forma_pagamento": "1",
        "itens": [{"id_produto": 311, "codigo_externo": c, "quantidade": 1} for c in codigos],
    }}


class TestOrcamentoReivindicado(unittest.TestCase):
    def test_ids_origem_segue_a_origem_do_lote(self):
        self.assertEqual(orcamento_integracao().ids_origem, [9001, 9002])
        self.assertEqual(orcamento_agrupado().ids_origem, [1, 2])

    def test_origem_padrao_e_escola(self):
        # Compatibilidade: código antigo que constrói sem `origem`.
        self.assertEqual(orcamento_agrupado().origem, ORIGEM_ESCOLA)
        self.assertEqual(orcamento_agrupado().integra_pedido_produto_ids, [])


class TestEscolhaDoSql(unittest.TestCase):
    def test_integracao_usa_o_sql_proprio_e_o_parametro_de_produtos(self):
        self.assertEqual(
            _arquivo_e_parametro(orcamento_integracao()),
            (ARQUIVO_INTEGRACAO, PARAMETRO_IDS_INTEGRACAO),
        )

    def test_escola_usa_sempre_o_sql_agrupado(self):
        # Desde 2026-10-07 não há modo de agrupamento: a origem escola tem um SQL só.
        self.assertEqual(
            _arquivo_e_parametro(orcamento_agrupado()),
            (ARQUIVO_AGRUPADO, PARAMETRO_IDS_ESCOLA),
        )

    def test_o_sql_agrupado_e_o_unico_de_escola_na_pasta(self):
        # O orcamento_unidade.sql foi apagado junto com o modo; um SQL de escola
        # sobrando na pasta seria código que ninguém chama, mas que o teste de
        # compilação continuaria pagando.
        sqls = sorted(p.name for p in modulo_payload.PASTA_SQL.glob("orcamento_*.sql"))
        self.assertEqual(sqls, [ARQUIVO_AGRUPADO, ARQUIVO_INTEGRACAO])

    def test_integracao_monta_com_o_parametro_de_produtos(self):
        conn = ConexaoFalsa([corpo_sql("9001", "9002")])
        montar_payload_orcamento(conn, orcamento_integracao(), "PageFlow")
        self.assertEqual(conn.parametros[PARAMETRO_IDS_INTEGRACAO], [9001, 9002])

    def test_o_sql_de_integracao_existe_e_declara_os_parametros(self):
        caminho = modulo_payload.PASTA_SQL / ARQUIVO_INTEGRACAO
        sql = caminho.read_text(encoding="utf-8-sig")
        # Só o SQL de verdade: os comentários explicam o que NÃO está lá e
        # fariam as asserções negativas darem falso positivo.
        corpo = "\n".join(
            linha for linha in sql.splitlines() if not linha.lstrip().startswith("--")
        )

        for parametro in (":integra_pedido_produto_ids", ":id_cliente", ":id_vendedor",
                          ":id_forma_pagamento", ":data_entrega"):
            self.assertIn(parametro, corpo)
        # obs_producao = JSON em texto, uma chave por tabela de origem, no
        # padrão do orcamento_agrupado.sql (2026-12-08). A descrição do pedido
        # do parceiro NÃO pode se perder no caminho; a data de entrega saiu.
        self.assertIn("))::text AS obs_producao", corpo)
        for chave in ("'integra_pedidos'", "'integra_pedido_produtos'", "'catalogo_bremen_modelos'",
                      "'bremen_itens_categoria'"):
            self.assertIn(chave, corpo)
        self.assertIn("'descricao', NULLIF(ip.descricao, '')", corpo)
        self.assertNotIn("'Data de Entrega: '", corpo)
        # Correções pedidas: codigo_externo presente, sem pedido_ids nem identifier fixo.
        self.assertIn("'codigo_externo', pr.produto_id::text", corpo)
        self.assertNotIn("pedido_ids", corpo)
        self.assertNotIn("'identifier'", corpo)
        # Capa/miolo pelas flags do componente, não por LIKE na descrição.
        self.assertIn("bc.is_capa", corpo)
        self.assertIn("bc.is_miolo", corpo)
        self.assertNotIn("LIKE '%CAPA%'", corpo)
        # (e) catálogo já está em cm: nada de dividir por 10 como na escola.
        self.assertIn("'altura', cbmc.altura_padrao", corpo)
        self.assertNotIn("altura_padrao::numeric / 10", corpo)


class TestPayloadIntegracao(unittest.TestCase):
    def test_monta_com_identifier_e_os_produtos_do_orcamento(self):
        conn = ConexaoFalsa([corpo_sql("9001", "9002")])

        corpo = montar_payload_orcamento(conn, orcamento_integracao(), "PageFlow")

        self.assertEqual(corpo["identifier"], "PageFlow")
        self.assertEqual(len(corpo["data"]["itens"]), 2)
        self.assertEqual(conn.parametros[PARAMETRO_IDS_INTEGRACAO], [9001, 9002])
        self.assertNotIn(PARAMETRO_IDS_ESCOLA, conn.parametros)
        self.assertEqual(conn.parametros["id_cliente"], 3407)
        self.assertEqual(conn.parametros["id_forma_pagamento"], "1")
        # A data de entrega do orçamento continua indo ao SQL (declarada lá).
        self.assertEqual(conn.parametros["data_entrega"], "01/12/2026")

    def test_a_data_de_entrega_vai_ao_sql_tambem_na_origem_escola(self):
        # Desde 2026-09-24 a data escolhida no "Enviar" vale nas duas origens:
        # os dois SQLs declaram :data_entrega e o parâmetro vai sempre.
        conn = ConexaoFalsa([corpo_sql("1", "2")])

        montar_payload_orcamento(conn, orcamento_agrupado(data_entrega="01/12/2026"), "PageFlow")

        self.assertEqual(conn.parametros["data_entrega"], "01/12/2026")

    def test_lote_de_escola_antigo_manda_none_e_o_sql_cai_no_formulario(self):
        # Lote que já estava na fila antes de 2026-09-24 está com a coluna nula;
        # o COALESCE do SQL volta para form.data_entrega, sem quebrar o envio.
        conn = ConexaoFalsa([corpo_sql("1", "2")])

        montar_payload_orcamento(conn, orcamento_agrupado(), "PageFlow")

        self.assertIsNone(conn.parametros["data_entrega"])

    def test_orcamento_de_integracao_sem_data_passa_none_ao_sql(self):
        # O CHECK do banco exige a data, mas o SQL trata NULL ('-') em vez de
        # derrubar o envio inteiro por um dado que o ERP nem usa para orçar.
        conn = ConexaoFalsa([corpo_sql("9001", "9002")])

        montar_payload_orcamento(conn, orcamento_integracao(data_entrega=None), "PageFlow")

        self.assertIsNone(conn.parametros["data_entrega"])

    def test_produto_descartado_pelo_sql_bloqueia_o_envio(self):
        conn = ConexaoFalsa([corpo_sql("9001")])
        with self.assertRaises(PayloadIncompleto) as ctx:
            montar_payload_orcamento(conn, orcamento_integracao(), "PageFlow")
        self.assertIn("[9002]", str(ctx.exception))
        self.assertIn("produtos", str(ctx.exception))

    def test_produto_de_outro_orcamento_bloqueia_o_envio(self):
        conn = ConexaoFalsa([corpo_sql("9001,9002,9999")])
        with self.assertRaises(PayloadIncompleto) as ctx:
            montar_payload_orcamento(conn, orcamento_integracao(), "PageFlow")
        self.assertIn("[9999]", str(ctx.exception))

    def test_codigo_externo_agrupado_tambem_vale_na_integracao(self):
        conn = ConexaoFalsa([corpo_sql("9001,9002")])
        corpo = montar_payload_orcamento(conn, orcamento_integracao(), "PageFlow")
        self.assertEqual(len(corpo["data"]["itens"]), 1)

    def test_sem_produto_vinculado_bloqueia_antes_do_sql(self):
        conn = ConexaoFalsa([corpo_sql("9001")])
        with self.assertRaises(PayloadIncompleto):
            montar_payload_orcamento(conn, orcamento_integracao(integra_pedido_produto_ids=[]), "PageFlow")
        self.assertIsNone(conn.parametros)

    def test_cabecalho_incompleto_aponta_o_cadastro_da_integracao(self):
        conn = ConexaoFalsa([corpo_sql("9001", "9002")])
        with self.assertRaises(PayloadIncompleto) as ctx:
            montar_payload_orcamento(conn, orcamento_integracao(cliente_id=None), "PageFlow")
        mensagem = str(ctx.exception)
        self.assertIn("Integração sem cliente", mensagem)
        self.assertIn("cadastro da integração", mensagem)
        self.assertIsNone(conn.parametros)

    def test_mais_de_uma_linha_do_sql_bloqueia(self):
        conn = ConexaoFalsa([corpo_sql("9001"), corpo_sql("9002")])
        with self.assertRaises(PayloadIncompleto) as ctx:
            montar_payload_orcamento(conn, orcamento_integracao(), "PageFlow")
        self.assertIn("integração", str(ctx.exception))


class BaixadorFalso:
    def __init__(self, falhar=()):
        self.falhar = set(falhar)
        self.urls = []

    def baixar(self, url, destino):
        self.urls.append(url)
        if url in self.falhar:
            raise RuntimeError("falha ao baixar (HTTP 404)")
        with open(destino, "wb") as arquivo:
            arquivo.write(b"%PDF-1.4 teste")
        return os.path.getsize(destino)


def linha_integracao(id_op, produto_id, tipo, url):
    """Linha como `fila.arquivos_da_aprovacao` devolve para lote de integração."""
    return {
        "id_op": id_op,
        "pedido_distribuicao_id": None,
        "integra_pedido_produto_id": produto_id,
        "arquivo_pdf_id": None,
        "arquivo_nome": f"{produto_id}_{tipo}.pdf",
        "url": url,
        "tipo_arquivo": tipo,
        "chave_arquivo": f"{produto_id}:{tipo}",
        "pasta": "Parceiro X - ORD-42",
    }


class TestChaveArquivo(unittest.TestCase):
    def test_usa_chave_do_sql_quando_existe(self):
        self.assertEqual(chave_arquivo({"chave_arquivo": "9001:capa_frente"}), "9001:capa_frente")

    def test_cai_no_arquivo_pdf_id_na_origem_escola(self):
        self.assertEqual(chave_arquivo({"arquivo_pdf_id": 77}), "77")


class TestDownloadIntegracao(unittest.TestCase):
    """Layout de pasta e linhas de `downloads_bremen` na origem INTEGRACAO.

    Reescrito na Fase 6b: antes exercitava a classe `DownloadArquivos`, do ciclo
    antigo, que baixava E gravava no banco. A classe saiu; o que sobrou e
    `baixar_arquivos_das_ops`, usada pelo handler `pcp.download_arquivos`. Os
    casos sao os mesmos, e continuam valendo a pena porque os testes do handler
    cobrem so a origem ESCOLA. Desde 2026-11-23 a OP vai direto em
    `<base>/<op>/` nas duas origens (sem pasta de integracao antes).

    A diferenca real: as linhas de `downloads_bremen` agora SAEM PRONTAS no
    retorno, em vez de serem gravadas aqui. Quem grava e o PageFlow, a partir do
    resultado do item da fila — o worker nao tem escrita em tabela de dominio.
    """

    def _baixar(self, arquivos, baixador=None):
        baixador = baixador or BaixadorFalso()
        base = tempfile.mkdtemp()

        total, erros, linhas_bremen = baixar_arquivos_das_ops(baixador, base, arquivos)

        resultado = {"sucesso": not erros, "total_arquivos": total, "erros": erros}
        return resultado, linhas_bremen, base, baixador

    def test_baixa_pdf_e_designs_na_pasta_da_integracao(self):
        arquivos = [
            linha_integracao(5000, 9001, "miolo", "https://x.public.blob.vercel-storage.com/a.pdf"),
            linha_integracao(5000, 9001, "capa_frente", "https://x.public.blob.vercel-storage.com/b.pdf"),
            linha_integracao(5000, 9001, "capa_verso", "https://x.public.blob.vercel-storage.com/c.pdf"),
        ]

        resultado, gravadas, base, baixador = self._baixar(arquivos)

        self.assertTrue(resultado["sucesso"])
        self.assertEqual(resultado["total_arquivos"], 3)
        self.assertEqual(len(baixador.urls), 3)
        # Pasta: <base>/<op>/ — sem pasta de integração antes.
        pasta = os.path.join(base, "5000")
        self.assertTrue(os.path.isdir(pasta))
        self.assertEqual(
            sorted(os.listdir(pasta)),
            ["9001_capa_frente.pdf", "9001_capa_verso.pdf", "9001_miolo.pdf"],
        )

    def test_grava_downloads_bremen_no_lado_de_integracao_do_arco(self):
        arquivos = [linha_integracao(5000, 9001, "miolo", "https://x.public.blob.vercel-storage.com/a.pdf")]

        _resultado, gravadas, _base, _baixador = self._baixar(arquivos)

        self.assertEqual(len(gravadas), 1)
        linha = gravadas[0]
        # CHECK ck_downloads_bremen_origem: exatamente uma das duas colunas.
        self.assertIsNone(linha["distribuicao_material_id"])
        self.assertEqual(linha["integra_pedido_produto_id"], 9001)
        # Não há pedido_arquivos_pdf para produto de integração.
        self.assertIsNone(linha["arquivo_pdf_id"])
        self.assertEqual(linha["id_ops"], 5000)
        self.assertEqual(linha["tipo_arquivo"], "miolo")
        self.assertGreater(linha["tamanho"], 0)

    def test_produto_sem_design_baixa_so_o_pdf(self):
        # O SQL já não devolve linha para URL vazia; aqui o serviço só recebe
        # o que existe e não inventa arquivo nenhum.
        arquivos = [linha_integracao(5000, 9001, "miolo", "https://x.public.blob.vercel-storage.com/a.pdf")]

        resultado, gravadas, _base, baixador = self._baixar(arquivos)

        self.assertEqual(resultado["total_arquivos"], 1)
        self.assertEqual(len(baixador.urls), 1)
        self.assertEqual(len(gravadas), 1)

    def test_falha_de_download_vira_erro_e_nao_grava_a_linha(self):
        ruim = "https://x.public.blob.vercel-storage.com/b.pdf"
        arquivos = [
            linha_integracao(5000, 9001, "miolo", "https://x.public.blob.vercel-storage.com/a.pdf"),
            linha_integracao(5000, 9001, "capa_frente", ruim),
        ]

        resultado, gravadas, _base, _baixador = self._baixar(arquivos, BaixadorFalso(falhar=[ruim]))

        self.assertFalse(resultado["sucesso"])
        self.assertEqual(resultado["total_arquivos"], 1)
        self.assertEqual(len(resultado["erros"]), 1)
        self.assertEqual([linha["tipo_arquivo"] for linha in gravadas], ["miolo"])

    def test_campo_pasta_do_sql_nao_entra_no_caminho(self):
        arquivo = linha_integracao(5000, 9001, "miolo", "https://x.public.blob.vercel-storage.com/a.pdf")
        arquivo["pasta"] = "Parceiro/X: ..\\teste"
        _resultado, _gravadas, base, _baixador = self._baixar([arquivo])

        # A OP fica direto na base: o nome vindo do SQL não vira pasta.
        self.assertEqual(os.listdir(base), ["5000"])


if __name__ == "__main__":
    unittest.main()
