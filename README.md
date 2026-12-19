# Papo de IA — link único

Aplicativo de conversa em salas privadas e abertas, com login por código de e-mail e assistente junto. Um endereço só para todo mundo: quem abre o link sempre pega a última versão publicada.

## Como funciona

- `index.html` — a página inteira do aplicativo (versão visível na tela, com aviso de nova versão).
- Banco e login: Supabase, com a trava de segurança no banco (RLS + funções). A chave pública do banco vai na página, como é normal nesse modelo; nenhuma chave secreta fica no código.
- `supabase-trava-v4.sql` — regras de segurança do banco. Roda no SQL Editor do Supabase, sem apagar dados, e pode rodar de novo.
- `TESTES-SEGURANCA.md` — matriz de testes como atacante, com duas contas.

## Atualizar

Publicar uma versão nova é só atualizar o `index.html` neste repositório: o GitHub Pages serve a versão nova no mesmo endereço e quem estiver com a página aberta recebe o aviso para atualizar.

## Segurança

O código da página é público e alterável por qualquer pessoa. Por isso a segurança mora no banco: mesmo chamando a API direto com código modificado, cada conta só lê e escreve o que tem direito — sala privada só para membros e convidados logados.
