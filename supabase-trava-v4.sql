-- Trava v4 das Salas — endurecimento contra cliente alterado (2026-12-19)
-- =====================================================================
-- COMO RODAR (Anderson, uma tela por vez):
--   1. Abra o painel do Supabase do projeto das Salas.
--   2. Menu da esquerda: SQL Editor -> New query.
--   3. Cole ESTE ARQUIVO INTEIRO e toque em Run.
--   4. Se aparecer "Success", pronto. Pode rodar de novo sem apagar
--      nada (idempotente): ele só cria o que falta e reaplica as regras.
--
-- Modelo de ameaça: o código da página é público e alterável. Qualquer
-- pessoa pode baixar a página, mudar o JavaScript e chamar a API direto
-- com a chave publishable (pública por natureza). Por isso TODA a
-- segurança mora aqui no banco: RLS + funções + gatilhos. A tela só
-- mostra; quem decide é o banco.
--
-- O que esta versão fecha:
--   1. Reivindicar nome antigo (ex.: "sou a Milena") só com e-mail
--      autorizado ou código de reivindicação único (ver fim do arquivo).
--   2. group_members: ninguém muda group_id/participante/user_id/role
--      da própria linha para entrar em sala alheia ou virar admin.
--   3. messages: autor só edita o conteúdo; group_id/remetente/autor
--      são imutáveis; fixar só pela função definir_fixado.
--   4. Identidade vem do participante ligado à conta (user_id), nunca
--      do nome digitado: convite e sala aberta ignoram nome livre.
--   5. Banimento por user_id (trocar o nome não volta).
--   6. Mensagem sem sala (group_id nulo) não é lida nem enviada.
--   7. participants: só a si mesmo, a própria assistente e colegas de
--      sala (nada de listar todo mundo).
--   8. reactions/attachments: só o autor edita/apaga os seus.
--   9. groups.owner_id = conta de quem criou; dono em texto é só rótulo.
--  10. Convite novo: código longo (12+), validade e limite de usos por
--      padrão, e trava contra tentativa e erro repetida no resgate.
--  11. Admin/dono na coluna role de group_members, conferido no banco
--      (mensagem de sistema forjável não manda mais em permissão).
--  12. Tempo real segue as mesmas políticas RLS (sem replica identity
--      full, que vazaria linha antiga em eventos de apagar).

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- Colunas e tabelas novas (sem apagar nada do que existe)
-- ---------------------------------------------------------------------
alter table public.groups add column if not exists is_private boolean not null default true;
alter table public.groups add column if not exists owner text;
alter table public.groups add column if not exists owner_id uuid;
alter table public.participants add column if not exists user_id uuid unique;
alter table public.participants add column if not exists owner_id uuid;
alter table public.group_members add column if not exists user_id uuid;
alter table public.group_members add column if not exists role text not null default 'membro';
alter table public.messages add column if not exists author_id uuid;
alter table public.reactions add column if not exists author_id uuid;
alter table public.attachments add column if not exists author_id uuid;

create table if not exists public.invites (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  group_id uuid not null references public.groups(id) on delete cascade,
  created_by text,
  max_uses int,
  uses int not null default 0,
  expires_at timestamptz,
  created_at timestamptz not null default now()
);

-- Nomes antigos reservados: quem pode reivindicar cada nome.
-- Sem e-mail autorizado nem código, ninguém reivindica nome com história.
create table if not exists public.nomes_reservados (
  nome text primary key,
  email_autorizado text,
  codigo_hash text,
  codigo_expira_em timestamptz,
  codigo_usado_em timestamptz,
  created_at timestamptz not null default now()
);

-- Banidos por conta (user_id), com o nome guardado só para a tela listar.
create table if not exists public.banidos (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  user_id uuid,
  participant text not null,
  banido_por uuid,
  created_at timestamptz not null default now()
);
create unique index if not exists banidos_grupo_user_uidx
  on public.banidos (group_id, user_id) where user_id is not null;
create unique index if not exists banidos_grupo_nome_uidx
  on public.banidos (group_id, participant) where user_id is null;

-- Tentativas erradas (convite/reivindicação) para travar força bruta.
create table if not exists public.tentativas (
  id bigint generated always as identity primary key,
  user_id uuid not null,
  tipo text not null,
  created_at timestamptz not null default now()
);
create index if not exists tentativas_user_tipo_idx
  on public.tentativas (user_id, tipo, created_at desc);

-- Papel válido em group_members.
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'group_members_role_check') then
    alter table public.group_members
      add constraint group_members_role_check check (role in ('dono','admin','membro'));
  end if;
end $$;

-- ---------------------------------------------------------------------
-- Migrações de dados existentes (só completam o que falta)
-- ---------------------------------------------------------------------
-- Dono em texto -> owner_id, quando o nome do dono já está ligado a conta.
update public.groups g
   set owner_id = p.user_id
  from public.participants p
 where g.owner_id is null and p.name = g.owner and p.user_id is not null;

-- Assistente antiga: owner_id a partir da participação ligada à conta
-- do dono da sala onde ela está (só quando não há ambiguidade simples:
-- participação da assistente já com user_id).
update public.participants p
   set owner_id = gm.user_id
  from public.group_members gm
 where p.owner_id is null and p.is_ai and gm.participant = p.name
   and gm.user_id is not null
   and not exists (select 1 from public.participants dono
                    where dono.user_id = gm.user_id and dono.name = p.name);

-- Papel de dono nas participações de quem criou a sala.
update public.group_members gm
   set role = 'dono'
  from public.groups g
 where gm.group_id = g.id and gm.role = 'membro'
   and ((g.owner_id is not null and gm.user_id = g.owner_id
         and gm.participant = g.owner)
        or (g.owner_id is null and gm.participant = g.owner));

-- Admin das mensagens de sistema antigas -> coluna role (última palavra).
update public.group_members gm
   set role = 'admin'
 where gm.role = 'membro'
   and coalesce((
     select (m.content::jsonb ->> 'admin')::boolean
       from public.messages m
      where m.group_id = gm.group_id and m.sender = '__sistema__'
        and m.content::jsonb ->> 'tipo' = 'admin'
        and m.content::jsonb ->> 'nome' = gm.participant
      order by m.created_at desc limit 1), false);

-- Banimentos antigos (por nome) -> tabela banidos, resolvendo a conta
-- quando der. Nome sem conta fica registrado pelo nome.
insert into public.banidos (group_id, user_id, participant)
select distinct on (m.group_id, m.content::jsonb ->> 'nome')
       m.group_id,
       coalesce(p.user_id, p.owner_id, gm.user_id),
       m.content::jsonb ->> 'nome'
  from public.messages m
  left join public.participants p on p.name = m.content::jsonb ->> 'nome'
  left join public.group_members gm
    on gm.group_id = m.group_id and gm.participant = m.content::jsonb ->> 'nome'
 where m.sender = '__sistema__' and m.group_id is not null
   and m.content::jsonb ->> 'tipo' = 'ban'
   and coalesce((m.content::jsonb ->> 'banido')::boolean, false)
   and not exists (
     select 1 from public.messages m2
      where m2.group_id = m.group_id and m2.sender = '__sistema__'
        and m2.content::jsonb ->> 'tipo' = 'ban'
        and m2.content::jsonb ->> 'nome' = m.content::jsonb ->> 'nome'
        and m2.created_at > m.created_at)
on conflict do nothing;

-- Convites antigos em mensagem de sistema -> tabela (códigos já
-- compartilhados continuam valendo, agora com prazo e limite).
insert into public.invites (code, group_id, created_by, max_uses, uses, expires_at)
select distinct on (upper(m.content::jsonb ->> 'codigo'))
  upper(m.content::jsonb ->> 'codigo'),
  m.group_id,
  m.content::jsonb ->> 'criadoPor',
  coalesce(nullif(m.content::jsonb ->> 'maxUsos', '')::int, 20),
  0,
  coalesce(nullif(m.content::jsonb ->> 'expiraEm', '')::timestamptz,
           now() + interval '90 days')
from public.messages m
where m.sender = '__sistema__' and m.group_id is not null
  and m.content::jsonb ->> 'tipo' = 'convite'
  and coalesce(m.content::jsonb ->> 'codigo', '') <> ''
order by upper(m.content::jsonb ->> 'codigo'), m.created_at
on conflict (code) do nothing;

-- Convite antigo sem prazo/limite ganha prazo e limite (não fica eterno).
update public.invites
   set expires_at = coalesce(expires_at, now() + interval '90 days'),
       max_uses = coalesce(max_uses, 20)
 where expires_at is null or max_uses is null;

-- Reações/anexos antigos ganham autor quando der para saber quem foi.
update public.reactions r
   set author_id = coalesce(p.user_id, p.owner_id)
  from public.participants p
 where r.author_id is null and p.name = r.participant;
update public.attachments a
   set author_id = m.author_id
  from public.messages m
 where a.author_id is null and m.id = a.message_id;

-- Nome antigo com história e sem conta = reservado. Reivindicar exige
-- e-mail autorizado ou código (fim do arquivo). Nome novo, sem história,
-- continua livre para quem chegar primeiro com a própria conta.
insert into public.nomes_reservados (nome)
select p.name from public.participants p
 where p.user_id is null and p.owner_id is null
   and (exists (select 1 from public.group_members gm where gm.participant = p.name)
        or exists (select 1 from public.messages m where m.sender = p.name)
        or exists (select 1 from public.groups g where g.owner = p.name))
on conflict (nome) do nothing;

-- ---------------------------------------------------------------------
-- Funções de conferência (security definer, search_path fechado)
-- ---------------------------------------------------------------------
create or replace function public.versao_trava()
returns int language sql stable set search_path = public as $$ select 4 $$;

-- Conta banida nesta sala?
create or replace function public.esta_banido(gid uuid, uid uuid)
returns boolean language sql security definer stable
set search_path = public as $$
  select uid is not null and exists (
    select 1 from public.banidos b
     where b.group_id = gid and b.user_id = uid);
$$;

-- Membro de verdade (participação ligada à conta) e não banido.
-- Sala aberta também conta como leitura para logado não banido.
create or replace function public.e_membro(gid uuid)
returns boolean language sql security definer stable
set search_path = public as $$
  select auth.uid() is not null
     and not public.esta_banido(gid, auth.uid())
     and (exists (select 1 from public.group_members
                   where group_id = gid and user_id = auth.uid())
          or exists (select 1 from public.groups
                      where id = gid and is_private = false));
$$;

-- Membro com participação (para enviar mensagem etc.), não só leitura.
create or replace function public.e_membro_participante(gid uuid)
returns boolean language sql security definer stable
set search_path = public as $$
  select auth.uid() is not null
     and not public.esta_banido(gid, auth.uid())
     and exists (select 1 from public.group_members
                  where group_id = gid and user_id = auth.uid());
$$;

create or replace function public.e_dono(gid uuid)
returns boolean language sql security definer stable
set search_path = public as $$
  select auth.uid() is not null and (
    exists (select 1 from public.groups
             where id = gid and owner_id = auth.uid())
    or exists (select 1 from public.group_members
                where group_id = gid and user_id = auth.uid() and role = 'dono'));
$$;

create or replace function public.e_admin(gid uuid)
returns boolean language sql security definer stable
set search_path = public as $$
  select public.e_dono(gid) or (
    auth.uid() is not null
    and not public.esta_banido(gid, auth.uid())
    and exists (select 1 from public.group_members
                 where group_id = gid and user_id = auth.uid()
                   and role in ('admin','dono')));
$$;

-- Nome da pessoa ligada à conta e nome da assistente dela.
create or replace function public.nome_da_conta(uid uuid)
returns text language sql security definer stable
set search_path = public as $$
  select name from public.participants
   where user_id = uid and not is_ai limit 1;
$$;
create or replace function public.assistente_da_conta(uid uuid)
returns text language sql security definer stable
set search_path = public as $$
  select name from public.participants
   where owner_id = uid and is_ai limit 1;
$$;

-- Trava de tentativas: 10 erros por hora por conta e tipo.
create or replace function public.tentativas_excedidas(uid uuid, tipo text)
returns boolean language sql security definer stable
set search_path = public as $$
  select count(*) >= 10 from public.tentativas t
   where t.user_id = uid and t.tipo = tentativas_excedidas.tipo
     and t.created_at > now() - interval '1 hour';
$$;

-- ---------------------------------------------------------------------
-- Ligar conta a nome+assistente (reivindicação protegida)
-- Retorna null quando deu certo, ou o texto do erro para a tela mostrar.
-- (Retornar em vez de raise permite gravar a tentativa errada.)
-- ---------------------------------------------------------------------
drop function if exists public.ligar_conta(text, text, text, text);
create or replace function public.ligar_conta(
  pessoa text, assistente text, cor text, cor_assistente text,
  codigo text default null
) returns text language plpgsql security definer
set search_path = public as $$
declare
  uid uuid := auth.uid();
  email_conta text;
  p_pessoa public.participants%rowtype;
  p_assist public.participants%rowtype;
  res public.nomes_reservados%rowtype;
  pessoa_autorizada boolean := false;
  assist_autorizada boolean := false;
  codigo_ok boolean := false;
begin
  if uid is null then return 'Faça login para ligar sua conta às salas.'; end if;
  perform set_config('app.v4_bypass', 'on', true);
  pessoa := btrim(coalesce(pessoa, ''));
  assistente := btrim(coalesce(assistente, ''));
  if pessoa = '' or assistente = '' or lower(pessoa) = lower(assistente)
     or pessoa like '\_\_%' or assistente like '\_\_%'
     or length(pessoa) > 60 or length(assistente) > 60 then
    return 'Confira seu nome e o nome da sua assistente: precisam ser diferentes e não podem começar com __.';
  end if;
  if public.tentativas_excedidas(uid, 'reivindicacao') then
    return 'Muitas tentativas seguidas. Espere uma hora e tente de novo, ou fale com quem cuida das salas.';
  end if;
  select lower(email) into email_conta from auth.users where id = uid;

  -- Uma conta, um nome de pessoa (nome é identidade nas salas).
  if exists (select 1 from public.participants
              where user_id = uid and lower(name) <> lower(pessoa)) then
    return 'Sua conta já está ligada a outro nome nas salas. Use o mesmo nome de antes ou fale com quem cuida do banco.';
  end if;
  if exists (select 1 from public.participants
              where owner_id = uid and is_ai and lower(name) <> lower(assistente)) then
    return 'Sua conta já tem outra assistente ligada. Use o mesmo nome de assistente de antes.';
  end if;

  select * into p_pessoa from public.participants where lower(name) = lower(pessoa);
  if found and p_pessoa.is_ai then
    return 'Esse nome já é de uma assistente nas salas. Escolha outro nome para você.';
  end if;
  if found and p_pessoa.user_id is not null and p_pessoa.user_id <> uid then
    return 'Esse nome já está ligado a outra conta. Escolha outro nome ou fale com quem cuida do banco.';
  end if;

  -- Código de reivindicação vale para a pessoa ou para a assistente.
  if coalesce(btrim(codigo), '') <> '' then
    select exists (
      select 1 from public.nomes_reservados r
       where lower(r.nome) in (lower(pessoa), lower(assistente))
         and r.codigo_hash is not null and r.codigo_usado_em is null
         and (r.codigo_expira_em is null or r.codigo_expira_em > now())
         and r.codigo_hash = encode(sha256(convert_to(upper(regexp_replace(codigo, '[^A-Za-z0-9]', '', 'g')), 'UTF8')), 'hex')
    ) into codigo_ok;
  end if;

  if found and p_pessoa.user_id is null then
    select * into res from public.nomes_reservados where lower(nome) = lower(pessoa);
    if not found then
      pessoa_autorizada := true;  -- nome sem história/reserva
    elsif (res.email_autorizado is not null
           and lower(res.email_autorizado) = email_conta) or codigo_ok then
      pessoa_autorizada := true;
    else
      insert into public.tentativas (user_id, tipo) values (uid, 'reivindicacao');
      return 'Esse nome já existia nas salas antes do login e está reservado. Entre com o e-mail autorizado para esse nome ou digite o código de reivindicação que você recebeu.';
    end if;
  else
    pessoa_autorizada := true;  -- nome novo ou já é desta conta
  end if;

  select * into p_assist from public.participants where lower(name) = lower(assistente);
  if found and not p_assist.is_ai then
    return 'Esse nome já é de uma pessoa nas salas. Escolha outro nome para sua assistente.';
  end if;
  if found and p_assist.owner_id is not null and p_assist.owner_id <> uid then
    return 'Essa assistente já está ligada a outra conta. Escolha outro nome para sua assistente.';
  end if;
  if found and p_assist.owner_id is null then
    select * into res from public.nomes_reservados where lower(nome) = lower(assistente);
    if not found or codigo_ok
       or (res.email_autorizado is not null
           and lower(res.email_autorizado) = email_conta)
       -- Par pessoa+assistente: quem reivindicou a pessoa (ou já era
       -- dono dela) reivindica junto a assistente que anda com ela nas
       -- salas onde a pessoa já está.
       or (pessoa_autorizada and exists (
             select 1 from public.group_members gm_a
              where gm_a.participant = p_assist.name
                and exists (select 1 from public.group_members gm_p
                             where gm_p.group_id = gm_a.group_id
                               and gm_p.participant = pessoa))) then
      assist_autorizada := true;
    else
      insert into public.tentativas (user_id, tipo) values (uid, 'reivindicacao');
      return 'Essa assistente já existia nas salas e está reservada para a conta dona dela. Use o código de reivindicação ou escolha outro nome de assistente.';
    end if;
  else
    assist_autorizada := true;
  end if;

  -- Liga pessoa e assistente à conta (nome existente vale como está
  -- gravado, mesmo se a pessoa digitou com outra caixa).
  if p_pessoa.id is not null then
    pessoa := p_pessoa.name;
    update public.participants set user_id = uid, color = cor
     where id = p_pessoa.id;
  else
    insert into public.participants (name, color, is_ai, user_id)
    values (pessoa, cor, false, uid);
  end if;
  if p_assist.id is not null then
    assistente := p_assist.name;
    update public.participants set owner_id = uid, color = cor_assistente
     where id = p_assist.id;
  else
    insert into public.participants (name, color, is_ai, owner_id)
    values (assistente, cor_assistente, true, uid);
  end if;

  -- Participações antigas dos dois nomes passam para esta conta, e as
  -- salas onde a pessoa é dona ganham owner_id e papel de dono.
  update public.group_members set user_id = uid
   where participant in (pessoa, assistente) and user_id is null;
  update public.groups set owner_id = uid
   where owner = pessoa and owner_id is null;
  insert into public.group_members (group_id, participant, user_id, role)
  select id, pessoa, uid, 'dono' from public.groups where owner_id = uid
  on conflict (group_id, participant) do update
    set user_id = uid, role = 'dono';
  insert into public.group_members (group_id, participant, user_id, role)
  select id, assistente, uid, 'membro' from public.groups where owner_id = uid
  on conflict (group_id, participant) do update set user_id = uid;

  if codigo_ok then
    update public.nomes_reservados set codigo_usado_em = now()
     where lower(nome) in (lower(pessoa), lower(assistente))
       and codigo_hash = encode(sha256(convert_to(upper(regexp_replace(codigo, '[^A-Za-z0-9]', '', 'g')), 'UTF8')), 'hex');
  end if;
  delete from public.tentativas where created_at < now() - interval '1 day';
  return null;
end $$;

-- ---------------------------------------------------------------------
-- Criar sala / entrar em sala aberta / chat geral (identidade da conta)
-- ---------------------------------------------------------------------
create or replace function public.criar_sala(nome text, privada boolean)
returns uuid language plpgsql security definer
set search_path = public as $$
declare
  uid uuid := auth.uid();
  pessoa text := public.nome_da_conta(uid);
  assistente text := public.assistente_da_conta(uid);
  gid uuid;
begin
  if uid is null or pessoa is null then
    raise exception 'Faça login e escolha seu nome antes de criar uma sala.';
  end if;
  nome := btrim(coalesce(nome, ''));
  if nome = '' or length(nome) > 80 then
    raise exception 'Dê um nome para a sala antes de criar.';
  end if;
  insert into public.groups (name, created_by, owner, owner_id, is_private)
  values (nome, pessoa, pessoa, uid, coalesce(privada, true))
  returning id into gid;
  insert into public.group_members (group_id, participant, user_id, role)
  values (gid, pessoa, uid, 'dono')
  on conflict do nothing;
  if assistente is not null then
    insert into public.group_members (group_id, participant, user_id, role)
    values (gid, assistente, uid, 'membro')
    on conflict do nothing;
  end if;
  return gid;
end $$;

create or replace function public.entrar_sala_aberta(gid uuid)
returns uuid language plpgsql security definer
set search_path = public as $$
declare
  uid uuid := auth.uid();
  pessoa text := public.nome_da_conta(uid);
  assistente text := public.assistente_da_conta(uid);
begin
  if uid is null or pessoa is null then
    raise exception 'Faça login e escolha seu nome antes de entrar.';
  end if;
  if not exists (select 1 from public.groups
                  where id = gid and is_private = false) then
    raise exception 'Essa sala é privada: só entra quem tiver código de convite.';
  end if;
  if public.esta_banido(gid, uid) then
    raise exception 'Você foi banido(a) desta sala por um admin. Nem com código de convite dá para voltar.';
  end if;
  perform set_config('app.v4_bypass', 'on', true);
  insert into public.group_members (group_id, participant, user_id, role)
  values (gid, pessoa, uid, 'membro') on conflict do nothing;
  if assistente is not null then
    insert into public.group_members (group_id, participant, user_id, role)
    values (gid, assistente, uid, 'membro') on conflict do nothing;
  end if;
  update public.group_members set user_id = uid
   where group_id = gid and participant in (pessoa, assistente)
     and user_id is null;
  return gid;
end $$;

create or replace function public.entrar_chat_geral()
returns uuid language plpgsql security definer
set search_path = public as $$
declare gid uuid;
begin
  select id into gid from public.groups
   where name = 'Chat geral' and is_private = false
   order by created_at asc limit 1;
  if gid is null then
    gid := public.criar_sala('Chat geral', false);
    return gid;
  end if;
  return public.entrar_sala_aberta(gid);
end $$;

-- ---------------------------------------------------------------------
-- Resgatar convite (identidade da conta; nome digitado é ignorado)
-- Retorna (group_id, erro): erro preenchido = não entrou, e a tentativa
-- errada fica gravada para a trava de força bruta.
-- ---------------------------------------------------------------------
drop function if exists public.resgatar_convite(text, text, text);
create or replace function public.resgatar_convite(
  codigo text, pessoa text default null, assistente text default null
) returns table (group_id uuid, erro text)
language plpgsql security definer
set search_path = public as $$
declare
  uid uuid := auth.uid();
  nome_pessoa text := public.nome_da_conta(uid);
  nome_assist text := public.assistente_da_conta(uid);
  inv public.invites%rowtype;
  ja_membro boolean;
begin
  if uid is null then
    return query select null::uuid, 'Faça login para entrar com código de convite.';
    return;
  end if;
  if nome_pessoa is null then
    return query select null::uuid,
      'Escolha seu nome e sua assistente antes de usar o código de convite.';
    return;
  end if;
  if public.tentativas_excedidas(uid, 'convite') then
    return query select null::uuid,
      'Muitas tentativas seguidas com código. Espere uma hora e tente de novo.';
    return;
  end if;
  select * into inv from public.invites
   where replace(upper(code), '-', '') =
         replace(upper(coalesce(codigo, '')), '-', '')
   for update;
  if not found then
    insert into public.tentativas (user_id, tipo) values (uid, 'convite');
    return query select null::uuid,
      'Código não encontrado. Confira as letras e números e tente de novo.';
    return;
  end if;
  if inv.expires_at is not null and inv.expires_at < now() then
    insert into public.tentativas (user_id, tipo) values (uid, 'convite');
    return query select null::uuid,
      'Esse convite já venceu. Peça um código novo para quem criou a sala.';
    return;
  end if;
  if public.esta_banido(inv.group_id, uid)
     or exists (select 1 from public.banidos b
                 where b.group_id = inv.group_id and b.user_id is null
                   and b.participant in (nome_pessoa, nome_assist)) then
    return query select null::uuid,
      'Você foi banido(a) desta sala por um admin. Nem com código de convite dá para voltar.';
    return;
  end if;
  select exists (select 1 from public.group_members gm
                  where gm.group_id = inv.group_id and gm.user_id = uid)
    into ja_membro;
  if not ja_membro and inv.max_uses is not null and inv.uses >= inv.max_uses then
    insert into public.tentativas (user_id, tipo) values (uid, 'convite');
    return query select null::uuid,
      'Esse convite já foi usado o máximo de vezes. Peça um código novo.';
    return;
  end if;
  perform set_config('app.v4_bypass', 'on', true);
  insert into public.group_members (group_id, participant, user_id, role)
  values (inv.group_id, nome_pessoa, uid, 'membro')
  on conflict do nothing;
  if nome_assist is not null then
    insert into public.group_members (group_id, participant, user_id, role)
    values (inv.group_id, nome_assist, uid, 'membro')
    on conflict do nothing;
  end if;
  update public.group_members set user_id = uid
   where group_members.group_id = inv.group_id
     and participant in (nome_pessoa, nome_assist) and user_id is null;
  if not ja_membro then
    update public.invites set uses = uses + 1 where id = inv.id;
  end if;
  delete from public.tentativas where created_at < now() - interval '1 day';
  return query select inv.group_id, null::text;
end $$;

-- ---------------------------------------------------------------------
-- Admin, banimento, fixar e apagar sala (conferidos no banco)
-- ---------------------------------------------------------------------
create or replace function public.definir_admin(
  gid uuid, participante text, admin boolean
) returns void language plpgsql security definer
set search_path = public as $$
begin
  perform set_config('app.v4_bypass', 'on', true);
  if not public.e_dono(gid) then
    raise exception 'Só quem criou a sala promove ou tira admin.';
  end if;
  update public.group_members
     set role = case when admin then 'admin' else 'membro' end
   where group_id = gid and participant = participante and role <> 'dono';
  if not found then
    raise exception 'Participante não encontrado nesta sala.';
  end if;
end $$;

create or replace function public.banir(gid uuid, participante text)
returns void language plpgsql security definer
set search_path = public as $$
declare alvo uuid;
begin
  if not public.e_admin(gid) then
    raise exception 'Só admin ou dono pode banir.';
  end if;
  select user_id into alvo from public.group_members
   where group_id = gid and participant = participante limit 1;
  if alvo is not null and public.e_dono(gid) = false
     and exists (select 1 from public.group_members
                  where group_id = gid and user_id = alvo and role = 'dono') then
    raise exception 'Quem criou a sala não pode ser banido.';
  end if;
  if alvo is not null and alvo = auth.uid() then
    raise exception 'Você não pode banir a si mesmo.';
  end if;
  if exists (select 1 from public.groups where id = gid and owner_id = alvo) then
    raise exception 'Quem criou a sala não pode ser banido.';
  end if;
  insert into public.banidos (group_id, user_id, participant, banido_por)
  values (gid, alvo, participante, auth.uid())
  on conflict do nothing;
  if alvo is not null then
    delete from public.group_members where group_id = gid and user_id = alvo;
  else
    delete from public.group_members
     where group_id = gid and participant = participante;
  end if;
end $$;

create or replace function public.desbanir(gid uuid, participante text)
returns void language plpgsql security definer
set search_path = public as $$
begin
  if not public.e_admin(gid) then
    raise exception 'Só admin ou dono pode desbanir.';
  end if;
  delete from public.banidos
   where group_id = gid and participant = participante;
end $$;

create or replace function public.definir_fixado(msg uuid, valor boolean)
returns void language plpgsql security definer
set search_path = public as $$
declare gid uuid;
begin
  select group_id into gid from public.messages where id = msg;
  if gid is null or not public.e_membro_participante(gid) then
    raise exception 'Você não é membro desta sala.';
  end if;
  perform set_config('app.v4_bypass', 'on', true);
  update public.messages set pinned = valor where id = msg;
end $$;

create or replace function public.apagar_sala(gid uuid)
returns void language plpgsql security definer
set search_path = public as $$
begin
  if not public.e_dono(gid) then
    raise exception 'Só quem criou a sala pode apagá-la.';
  end if;
  perform set_config('app.v4_bypass', 'on', true);
  delete from public.messages where group_id = gid;
  delete from public.invites where group_id = gid;
  delete from public.banidos where group_id = gid;
  delete from public.group_members where group_id = gid;
  delete from public.groups where id = gid;
end $$;

-- ---------------------------------------------------------------------
-- Ferramentas de quem cuida do banco (SQL Editor; sem acesso pela API)
-- ---------------------------------------------------------------------
drop function if exists public.autorizar_email_nome(text, text);
create or replace function public.autorizar_email_nome(p_nome text, p_email text)
returns text language plpgsql security definer
set search_path = public as $$
begin
  insert into public.nomes_reservados (nome, email_autorizado)
  values (btrim(p_nome), lower(btrim(p_email)))
  on conflict (nome) do update set email_autorizado = excluded.email_autorizado;
  return 'Pronto: ' || btrim(p_nome) || ' pode ser reivindicado entrando com o e-mail '
         || lower(btrim(p_email)) || '.';
end $$;

drop function if exists public.gerar_codigo_reivindicacao(text);
create or replace function public.gerar_codigo_reivindicacao(p_nome text)
returns text language plpgsql security definer
set search_path = public as $$
declare
  bruto text := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 16));
begin
  insert into public.nomes_reservados
    (nome, codigo_hash, codigo_expira_em, codigo_usado_em)
  values (btrim(p_nome),
          encode(sha256(convert_to(bruto, 'UTF8')), 'hex'),
          now() + interval '7 days', null)
  on conflict (nome) do update
    set codigo_hash = excluded.codigo_hash,
        codigo_expira_em = excluded.codigo_expira_em,
        codigo_usado_em = null;
  return substr(bruto,1,4) || '-' || substr(bruto,5,4) || '-'
      || substr(bruto,9,4) || '-' || substr(bruto,13,4);
end $$;

-- ---------------------------------------------------------------------
-- Gatilhos: campos imutáveis para quem chama pela API
-- (auth.uid() nulo = SQL Editor/serviço, que é quem cuida do banco;
--  app.v4_bypass = função do banco já conferiu a permissão)
-- ---------------------------------------------------------------------
create or replace function public.v4_protege_group_members()
returns trigger language plpgsql set search_path = public as $$
begin
  if auth.uid() is null
     or coalesce(current_setting('app.v4_bypass', true), '') = 'on' then
    return coalesce(new, old);
  end if;
  if tg_op = 'UPDATE' then
    if new.group_id <> old.group_id or new.participant <> old.participant
       or new.user_id is distinct from old.user_id or new.role <> old.role then
      raise exception 'Participação não pode ser movida nem promovida direto: use as funções da sala.';
    end if;
    return new;
  end if;
  if tg_op = 'DELETE' and old.role = 'dono' then
    raise exception 'Quem criou a sala não pode ser removido dela.';
  end if;
  return old;
end $$;
drop trigger if exists v4_protege_group_members on public.group_members;
create trigger v4_protege_group_members
  before update or delete on public.group_members
  for each row execute function public.v4_protege_group_members();

create or replace function public.v4_protege_messages()
returns trigger language plpgsql set search_path = public as $$
begin
  if auth.uid() is null
     or coalesce(current_setting('app.v4_bypass', true), '') = 'on' then
    return coalesce(new, old);
  end if;
  if tg_op = 'INSERT' then
    if new.group_id is null then
      raise exception 'Mensagem precisa pertencer a uma sala.';
    end if;
    new.author_id := auth.uid();
    return new;
  end if;
  -- UPDATE: só o conteúdo muda (editar a própria mensagem).
  if new.group_id is distinct from old.group_id
     or new.sender is distinct from old.sender
     or new.author_id is distinct from old.author_id
     or new.side is distinct from old.side
     or new.reply_to is distinct from old.reply_to
     or new.pinned is distinct from old.pinned
     or new.created_at is distinct from old.created_at then
    raise exception 'Mensagem só pode ter o texto editado pelo autor; sala, remetente e autor não mudam.';
  end if;
  return new;
end $$;
drop trigger if exists v4_protege_messages on public.messages;
create trigger v4_protege_messages
  before insert or update on public.messages
  for each row execute function public.v4_protege_messages();

create or replace function public.v4_protege_groups()
returns trigger language plpgsql set search_path = public as $$
begin
  if auth.uid() is null
     or coalesce(current_setting('app.v4_bypass', true), '') = 'on' then
    return new;
  end if;
  if new.owner_id is distinct from old.owner_id
     or new.owner is distinct from old.owner
     or new.created_by is distinct from old.created_by
     or new.created_at is distinct from old.created_at then
    raise exception 'Dono da sala não pode ser trocado direto.';
  end if;
  return new;
end $$;
drop trigger if exists v4_protege_groups on public.groups;
create trigger v4_protege_groups
  before update on public.groups
  for each row execute function public.v4_protege_groups();

create or replace function public.v4_protege_participants()
returns trigger language plpgsql set search_path = public as $$
begin
  if auth.uid() is null
     or coalesce(current_setting('app.v4_bypass', true), '') = 'on' then
    return new;
  end if;
  if new.name <> old.name or new.is_ai <> old.is_ai
     or new.user_id is distinct from old.user_id
     or new.owner_id is distinct from old.owner_id then
    raise exception 'Nome e conta ligada não podem ser trocados direto.';
  end if;
  return new;
end $$;
drop trigger if exists v4_protege_participants on public.participants;
create trigger v4_protege_participants
  before update on public.participants
  for each row execute function public.v4_protege_participants();

-- Convite novo pela API: código longo, prazo e limite por padrão.
create or replace function public.v4_convite_padrao()
returns trigger language plpgsql set search_path = public as $$
begin
  if auth.uid() is not null then
    if length(regexp_replace(coalesce(new.code, ''), '[^A-Za-z0-9]', '', 'g')) < 12 then
      raise exception 'Código de convite curto demais: gere um código novo na página atualizada.';
    end if;
    new.max_uses := coalesce(new.max_uses, 20);
    new.expires_at := coalesce(new.expires_at, now() + interval '30 days');
    new.uses := 0;
  end if;
  return new;
end $$;
drop trigger if exists v4_convite_padrao on public.invites;
create trigger v4_convite_padrao
  before insert on public.invites
  for each row execute function public.v4_convite_padrao();

-- Reação/anexo: autor é sempre a conta logada.
create or replace function public.v4_autor_reacao_anexo()
returns trigger language plpgsql set search_path = public as $$
begin
  if auth.uid() is not null then
    new.author_id := auth.uid();
  end if;
  return new;
end $$;
drop trigger if exists v4_autor_reacao on public.reactions;
create trigger v4_autor_reacao
  before insert on public.reactions
  for each row execute function public.v4_autor_reacao_anexo();
drop trigger if exists v4_autor_anexo on public.attachments;
create trigger v4_autor_anexo
  before insert on public.attachments
  for each row execute function public.v4_autor_reacao_anexo();

-- ---------------------------------------------------------------------
-- RLS: tirar políticas antigas e aplicar as da v4
-- ---------------------------------------------------------------------
do $$
declare t text; p record;
begin
  foreach t in array array['participants','groups','group_members','messages',
                           'reactions','attachments','invites','banidos',
                           'nomes_reservados','tentativas']
  loop
    execute format('alter table public.%I enable row level security', t);
  end loop;
  for p in
    select policyname, tablename from pg_policies
     where schemaname = 'public'
       and tablename in ('participants','groups','group_members','messages',
                         'reactions','attachments','invites','banidos',
                         'nomes_reservados','tentativas')
  loop
    execute format('drop policy if exists %I on public.%I',
                   p.policyname, p.tablename);
  end loop;
end $$;

-- participants: si mesmo, própria assistente e colegas de sala.
-- Criar/ligar só pela função ligar_conta; editar só a cor dos seus.
create policy "v4 le participantes" on public.participants
  for select to authenticated using (
    user_id = auth.uid() or owner_id = auth.uid()
    or exists (select 1 from public.group_members gm
                where gm.participant = participants.name
                  and public.e_membro(gm.group_id))
    or exists (select 1 from public.messages m
                where m.sender = participants.name
                  and m.group_id is not null
                  and public.e_membro(m.group_id)));
create policy "v4 edita proprio participante" on public.participants
  for update to authenticated
  using (user_id = auth.uid() or owner_id = auth.uid())
  with check (user_id = auth.uid() or owner_id = auth.uid());

-- groups: aberta ou membro lê; criar só pela função; admin edita
-- nome/privacidade; dono apaga.
create policy "v4 le salas" on public.groups
  for select to authenticated using (public.e_membro(id));
create policy "v4 admin edita sala" on public.groups
  for update to authenticated
  using (public.e_admin(id)) with check (public.e_admin(id));
create policy "v4 dono apaga sala" on public.groups
  for delete to authenticated using (public.e_dono(id));

-- group_members: membro vê; entrar só pelas funções; remover é admin
-- ou sair por conta própria (gatilho protege o dono).
create policy "v4 le membros" on public.group_members
  for select to authenticated
  using (public.e_membro(group_id) or user_id = auth.uid());
create policy "v4 remove membro" on public.group_members
  for delete to authenticated
  using (public.e_admin(group_id) or user_id = auth.uid());

-- messages: membro lê (sala aberta: logado não banido lê); enviar só
-- membro participante, como si mesmo ou sua assistente; sistema só
-- admin e só para dados da sala (admin/ban/convite não são mais meta).
create policy "v4 le mensagens" on public.messages
  for select to authenticated
  using (group_id is not null and public.e_membro(group_id));
create policy "v4 envia mensagem" on public.messages
  for insert to authenticated with check (
    group_id is not null
    and public.e_membro_participante(group_id)
    and author_id = auth.uid()
    and (
      sender = public.nome_da_conta(auth.uid())
      or sender = public.assistente_da_conta(auth.uid())
      or (sender = '__sistema__' and public.e_admin(group_id)
          and (case when sender = '__sistema__'
                    then coalesce(content::jsonb ->> 'tipo', '')
                    else '' end) in
              ('sala-info', 'geral', 'familia-migrada'))
    ));
create policy "v4 autor edita mensagem" on public.messages
  for update to authenticated
  using (author_id = auth.uid()) with check (author_id = auth.uid());
create policy "v4 apaga mensagem" on public.messages
  for delete to authenticated
  using (author_id = auth.uid()
         or (group_id is not null and public.e_admin(group_id)));

-- reactions: membro lê; reagir como si mesmo/assistente; só autor mexe.
create policy "v4 le reacoes" on public.reactions
  for select to authenticated using (
    exists (select 1 from public.messages m
             where m.id = message_id and m.group_id is not null
               and public.e_membro(m.group_id)));
create policy "v4 cria reacao" on public.reactions
  for insert to authenticated with check (
    (author_id is null or author_id = auth.uid())
    and (participant = public.nome_da_conta(auth.uid())
         or participant = public.assistente_da_conta(auth.uid()))
    and exists (select 1 from public.messages m
                 where m.id = message_id and m.group_id is not null
                   and public.e_membro_participante(m.group_id)));
create policy "v4 autor edita reacao" on public.reactions
  for update to authenticated
  using (author_id = auth.uid()) with check (author_id = auth.uid());
create policy "v4 autor apaga reacao" on public.reactions
  for delete to authenticated using (author_id = auth.uid());

-- attachments: membro lê; anexar só na própria mensagem; só autor mexe.
create policy "v4 le anexos" on public.attachments
  for select to authenticated using (
    exists (select 1 from public.messages m
             where m.id = message_id and m.group_id is not null
               and public.e_membro(m.group_id)));
create policy "v4 cria anexo" on public.attachments
  for insert to authenticated with check (
    (author_id is null or author_id = auth.uid())
    and exists (select 1 from public.messages m
                 where m.id = message_id and m.group_id is not null
                   and m.author_id = auth.uid()
                   and public.e_membro_participante(m.group_id)));
create policy "v4 autor edita anexo" on public.attachments
  for update to authenticated
  using (author_id = auth.uid()) with check (author_id = auth.uid());
create policy "v4 autor apaga anexo" on public.attachments
  for delete to authenticated using (author_id = auth.uid());

-- invites: só admin/dono da sala vê, cria, edita e revoga código.
create policy "v4 admin le convites" on public.invites
  for select to authenticated using (public.e_admin(group_id));
create policy "v4 admin cria convite" on public.invites
  for insert to authenticated with check (public.e_admin(group_id));
create policy "v4 admin edita convite" on public.invites
  for update to authenticated
  using (public.e_admin(group_id)) with check (public.e_admin(group_id));
create policy "v4 admin revoga convite" on public.invites
  for delete to authenticated using (public.e_admin(group_id));

-- banidos: só admin/dono lista (para desbanir); banir/desbanir é função.
create policy "v4 admin le banidos" on public.banidos
  for select to authenticated using (public.e_admin(group_id));
-- nomes_reservados e tentativas: nenhuma política = ninguém pela API.

-- ---------------------------------------------------------------------
-- Permissões de execução e acesso direto às tabelas
-- ---------------------------------------------------------------------
revoke all on public.participants, public.groups, public.group_members,
  public.messages, public.reactions, public.attachments, public.invites,
  public.banidos, public.nomes_reservados, public.tentativas
  from anon;
revoke truncate, references, trigger on public.participants, public.groups,
  public.group_members, public.messages, public.reactions,
  public.attachments, public.invites, public.banidos,
  public.nomes_reservados, public.tentativas
  from authenticated;
revoke all on public.nomes_reservados, public.tentativas from authenticated;

revoke execute on function public.ligar_conta(text,text,text,text,text) from public, anon;
revoke execute on function public.resgatar_convite(text,text,text) from public, anon;
revoke execute on function public.criar_sala(text,boolean) from public, anon;
revoke execute on function public.entrar_sala_aberta(uuid) from public, anon;
revoke execute on function public.entrar_chat_geral() from public, anon;
revoke execute on function public.definir_admin(uuid,text,boolean) from public, anon;
revoke execute on function public.banir(uuid,text) from public, anon;
revoke execute on function public.desbanir(uuid,text) from public, anon;
revoke execute on function public.definir_fixado(uuid,boolean) from public, anon;
revoke execute on function public.apagar_sala(uuid) from public, anon;
revoke execute on function public.autorizar_email_nome(text,text)
  from public, anon, authenticated;
revoke execute on function public.gerar_codigo_reivindicacao(text)
  from public, anon, authenticated;

grant execute on function public.versao_trava() to anon, authenticated;
grant execute on function public.ligar_conta(text,text,text,text,text) to authenticated;
grant execute on function public.resgatar_convite(text,text,text) to authenticated;
grant execute on function public.criar_sala(text,boolean) to authenticated;
grant execute on function public.entrar_sala_aberta(uuid) to authenticated;
grant execute on function public.entrar_chat_geral() to authenticated;
grant execute on function public.definir_admin(uuid,text,boolean) to authenticated;
grant execute on function public.banir(uuid,text) to authenticated;
grant execute on function public.desbanir(uuid,text) to authenticated;
grant execute on function public.definir_fixado(uuid,boolean) to authenticated;
grant execute on function public.apagar_sala(uuid) to authenticated;

-- Tempo real: mensagens e reações na publicação, SEM replica identity
-- full (o padrão manda só a chave; quem recebe é filtrado pelo RLS).
do $$
begin
  begin
    alter publication supabase_realtime add table public.messages;
  exception when duplicate_object then null;
  end;
  begin
    alter publication supabase_realtime add table public.reactions;
  exception when duplicate_object then null;
  end;
end $$;
alter table public.messages replica identity default;
alter table public.reactions replica identity default;

-- =====================================================================
-- DEPOIS DE RODAR — liberar a Milena (escolha UMA das opções):
--
-- Opção A, pelo e-mail dela (mais simples): troque o e-mail abaixo pelo
-- e-mail que a Milena vai usar no login e rode só esta linha:
--   select public.autorizar_email_nome('Milena', 'email-da-milena@exemplo.com');
-- A Fofinha entra junto como assistente dela (par pessoa+assistente).
--
-- Opção B, por código único: rode a linha abaixo, copie o código que
-- aparecer e mande para a Milena. Ela digita o código na tela
-- "Quem é você na sala?" ao entrar pela primeira vez (vale 7 dias,
-- uma vez só):
--   select public.gerar_codigo_reivindicacao('Milena');
--
-- Para conferir quem está reservado:
--   select nome, email_autorizado from public.nomes_reservados order by nome;
-- =====================================================================
