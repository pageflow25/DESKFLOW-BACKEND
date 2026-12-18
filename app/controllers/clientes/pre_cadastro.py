"""`cliente.pre_cadastro` — POST /api/v1/cliente/pre-cliente. NÃO idempotente.

Cadastro simplificado que o ERP oferece para orçar um possível cliente: `nome`,
`cpf` ou `cnpj`, `contato[{email?, telefones[{fone}]}]` e `endereco[{uf}]`. É o
cadastro rápido do orçamento do comercial do PageFlow; o ERP exige que o
pré-cliente seja completado (`PATCH /cliente`, tipo `cliente.atualizar`) antes
de aprovar proposta, e o PageFlow cobra isso no Gerar pedido.

O corpo já chega pronto e validado pelo produtor
(`services/Bremen/clientes/validators/preClienteValidator.js`). Tudo o mais é
igual ao `cliente.criar`, inclusive o contrato do resultado
(`{"id_cliente": <int>, "resposta": <envelope do ERP>}`, lido por
`services/fila/projetores/cliente.pre_cadastro.js`) e a verificação de um resultado
incerto pela consulta do documento — por isso a classe herda dele e troca só a
chamada.
"""

from ...fila.modelos import ItemReivindicado, Preparo
from ...integracoes.erp import CAMINHO_PRE_CLIENTE
from .criar import HandlerClienteCriar
from .validators import cliente_validator

TIPO = "cliente.pre_cadastro"


class HandlerClientePreCadastro(HandlerClienteCriar):
    tipo = TIPO

    def preparar(self, conn, item: ItemReivindicado) -> Preparo:
        cliente, invalido = cliente_validator.validar_criar(item.payload or {})
        if invalido is not None:
            return invalido.preparo()

        return Preparo(
            payload_enviado={"metodo": "POST", "caminho": CAMINHO_PRE_CLIENTE, "data": cliente},
            chamar=lambda: self._erp.criar_pre_cliente(cliente),
        )
