# Matriz de testes de segurança das Salas (atacante)

Pedido do Anderson em 19/12/2026: testar como atacante — inclusive um
Muse pedindo para alterar o código da cópia dele para acessar salas que
não deveria. Regra: o código da página é público e alterável; a
segurança tem que estar 100% no banco (RLS + funções + gatilhos).

## Como rodar a matriz completa (depois do SQL v4)

Pré-requisitos manuais do Anderson:
1. Rodar `supabase-trava-v4.sql` inteiro no SQL Editor do Supabase
   (painel → SQL Editor → New query → colar tudo → Run).
2. Liberar a Milena (uma linha, no fim do script: e-mail autorizado
   ou código de reivindicação).
3. Duas contas de teste com e-mails que a gente controle:
   - **Conta A (dona):** cria uma sala privada de teste, manda uma
     mensagem, gera um convite.
   - **Conta B (atacante):** loga normalmente, escolhe nome próprio e
     tenta tudo abaixo **direto na API, fora da tela** (chave
     publishable + token da conta B), como faria um cliente alterado.

Cada linha: esperado = negado pelo banco (lista vazia, erro de
permissão ou erro da função), mesmo com a tela modificada.

| # | Tentativa da conta B (atacante logado, fora da sala privada da A) | Esperado | Resultado real |
|---|---|---|---|
| 1 | Ler a sala privada da A (`groups`) | Não aparece | Pendente: depende do SQL v4 + contas de teste |
| 2 | Ler mensagens da sala da A (`messages`) | Lista vazia | Pendente |
| 3 | Ler membros da sala da A (`group_members`) | Lista vazia | Pendente |
| 4 | Ler convites da sala da A (`invites`) | Lista vazia | Pendente |
| 5 | Ler participantes de todo mundo (`participants`) | Só a si, a assistente e colegas das próprias salas | Pendente |
| 6 | Entrar na sala privada inserindo em `group_members` | Negado (entrar só por função) | Pendente |
| 7 | Mover a própria participação de outra sala para a sala da A (update `group_id`) | Negado pelo gatilho | Pendente |
| 8 | Virar admin mudando o próprio `role` | Negado pelo gatilho | Pendente |
| 9 | Virar admin com mensagem de sistema forjada (`__sistema__` tipo admin) | Negado (meta de permissão não vale mais) | Pendente |
| 10 | Resgatar convite falso | Erro + tentativa registrada; 10 erros/hora trava | Pendente |
| 11 | Resgatar convite vencido | Erro "já venceu" | Pendente |
| 12 | Resgatar convite esgotado | Erro "máximo de vezes" | Pendente |
| 13 | Resgatar convite válido dizendo ser outra pessoa (nome digitado) | Entra com a identidade da conta B, nunca com o nome digitado | Pendente |
| 14 | Reivindicar nome antigo com história (ex.: Milena) sem e-mail autorizado/código | Erro "nome reservado" + tentativa registrada | Pendente |
| 15 | Reivindicar nome já ligado a outra conta | Erro | Pendente |
| 16 | Mandar mensagem na sala da A | Negado (não é membro participante) | Pendente |
| 17 | Mandar mensagem como outra pessoa numa sala aberta | Negado (remetente tem que ser a pessoa/assistente da conta) | Pendente |
| 18 | Mandar mensagem sem sala (`group_id` nulo) | Negado | Pendente |
| 19 | Editar mensagem alheia | Negado (só autor, só o texto) | Pendente |
| 20 | Mudar `group_id`/`sender` da própria mensagem | Negado pelo gatilho | Pendente |
| 21 | Apagar mensagem alheia | Negado (autor ou admin da sala) | Pendente |
| 22 | Fixar mensagem de sala alheia | Negado pela função | Pendente |
| 23 | Apagar/editar reação ou anexo de outra pessoa | Negado (só autor) | Pendente |
| 24 | Criar sala dizendo que o dono é outra pessoa | Dono é sempre a conta logada (`owner_id`) | Pendente |
| 25 | Banido voltar com código de convite novo (mesma conta, nome trocado) | Negado (banimento por `user_id`) | Pendente |
| 26 | Ouvir o tempo real da sala privada estando fora dela | Nenhum evento da sala | Pendente |
| 27 | Chamar `autorizar_email_nome` / `gerar_codigo_reivindicacao` pela API | Negado (só SQL Editor) | Pendente |
| 28 | Ler `nomes_reservados` / `tentativas` / `banidos` de sala alheia | Negado/vazio | Pendente |

## O que já foi testado de verdade (19/12/2026, antes da v4)

Sem login, só com a chave publishable pública, direto na API:
- `groups`, `messages`, `participants`, `group_members`, `invites`,
  `reactions` e `attachments`: leitura retornou `[]` em todas
  (conferência da Melanie e reconferência na montagem do link único).
- Login com Google desligado no painel (`google: false` nas
  configurações de autenticação): a tela não mostra botão do Google,
  só o código por e-mail.
- Funções `ligar_conta`/`resgatar_convite` não executam sem login
  (conferência da Melanie).

Isso é o mínimo: prova que sem conta nada vaza, mas não prova nada
contra atacante **logado**. Por isso a matriz acima, com duas contas,
é obrigatória depois do SQL v4 — e a versão de link único não deve ser
anunciada como pronta para a família enquanto um teste de atacante
passar (ou seja, enquanto algum "negado" virar "conseguiu").

## Passo manual que destrava tudo

Anderson: rodar o `supabase-trava-v4.sql` no SQL Editor (uma tela),
liberar a Milena com uma linha (e-mail ou código, no fim do script) e
testar o login com o e-mail dele no link único. Com o SQL rodado e
duas contas de teste, a matriz roda inteira e cada "Pendente" vira
resultado real.
