-- Trava v5 do Papo de IA (decisões de Anderson, 2026-12-19)
-- 1) Sala que a pessoa não foi convidada nem aparece para ela.
-- 2) Convite serve uma vez só, para o e-mail convidado.
-- Rodar no SQL Editor do Supabase. Não apaga dados. Pode rodar de novo.

create or replace function public.versao_trava()
returns int language sql stable set search_path = public as $$ select 5 $$;

-- Membro é só quem tem participação ligada à conta.
-- Sala aberta não conta mais como leitura.
create or replace function public.e_membro(gid uuid)
returns boolean language sql security definer stable
set search_path = public as $$
  select auth.uid() is not null
     and not public.esta_banido(gid, auth.uid())
     and exists (select 1 from public.group_members
                  where group_id = gid and user_id = auth.uid());
$$;

-- Criar sala: sempre privada.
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
  values (nome, pessoa, pessoa, uid, true)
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

-- Entrar sem convite: só Chat geral, ou o dono voltando à própria sala.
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
                  where id = gid
                    and ((name = 'Chat geral' and is_private = false)
                         or owner_id = uid)) then
    raise exception 'Essa sala é privada: só entra quem tiver código de convite.';
  end if;
  if public.esta_banido(gid, uid) then
    raise exception 'Você foi banido(a) desta sala por um admin. Nem com código de convite dá para voltar.';
  end if;
  perform set_config('app.v4_bypass', 'on', true);
  insert into public.group_members (group_id, participant, user_id, role)
  values (gid, pessoa, uid,
          case when exists (select 1 from public.groups
                             where id = gid and owner_id = uid)
               then 'dono' else 'membro' end)
  on conflict do nothing;
  if assistente is not null then
    insert into public.group_members (group_id, participant, user_id, role)
    values (gid, assistente, uid, 'membro') on conflict do nothing;
  end if;
  update public.group_members set user_id = uid
   where group_id = gid and participant in (pessoa, assistente)
     and user_id is null;
  return gid;
end $$;

-- Salas existentes que não são o Chat geral viram privadas.
update public.groups set is_private = true
 where name <> 'Chat geral' and is_private = false;

-- Leitura de salas: só membro ou dono. Quem não foi convidado nem vê.
drop policy if exists "v4 le salas" on public.groups;
drop policy if exists "v5 le salas" on public.groups;
create policy "v5 le salas" on public.groups
  for select to authenticated
  using (public.e_membro(id) or owner_id = auth.uid()
         or (name = 'Chat geral' and is_private = false));

-- Convite único por e-mail.
alter table public.invites add column if not exists invited_email text;

update public.invites
   set expires_at = now()
 where invited_email is null and uses = 0;

create or replace function public.v4_convite_padrao()
returns trigger language plpgsql set search_path = public as $$
begin
  if auth.uid() is not null then
    if length(regexp_replace(coalesce(new.code, ''), '[^A-Za-z0-9]', '', 'g')) < 12 then
      raise exception 'Código de convite curto demais: gere um código novo na página atualizada.';
    end if;
    if coalesce(btrim(new.invited_email), '') = '' then
      raise exception 'Convite precisa do e-mail da pessoa convidada: cada código serve uma vez, para um e-mail só.';
    end if;
    new.invited_email := lower(btrim(new.invited_email));
    new.max_uses := 1;
    new.expires_at := coalesce(new.expires_at, now() + interval '30 days');
    new.uses := 0;
  end if;
  return new;
end $$;

create or replace function public.resgatar_convite(
  codigo text, pessoa text default null, assistente text default null
) returns table (group_id uuid, erro text)
language plpgsql security definer
set search_path = public as $$
declare
  uid uuid := auth.uid();
  email_conta text := lower(coalesce(auth.jwt() ->> 'email', ''));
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
  if inv.invited_email is null or lower(inv.invited_email) <> email_conta then
    insert into public.tentativas (user_id, tipo) values (uid, 'convite');
    return query select null::uuid,
      'Esse convite foi feito para outro e-mail. Entre com o e-mail convidado ou peça um convite novo.';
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
  if not ja_membro and inv.uses >= 1 then
    insert into public.tentativas (user_id, tipo) values (uid, 'convite');
    return query select null::uuid,
      'Esse convite já foi usado. Cada código serve uma vez: peça um novo.';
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

revoke execute on function public.resgatar_convite(text,text,text) from public, anon;
grant execute on function public.resgatar_convite(text,text,text) to authenticated;
grant execute on function public.versao_trava() to anon, authenticated;
