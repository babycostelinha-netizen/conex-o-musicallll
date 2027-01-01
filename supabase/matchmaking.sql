-- Conexão Musical: partida rápida (matchmaking).
-- Execute UMA VEZ no Supabase SQL Editor, depois de cartas-de-acao.sql e salas.sql.
-- Pode ser executado de novo sem problema.

alter table public.rooms add column if not exists matchmade boolean not null default false;
alter table public.room_players add column if not exists idle_strikes integer not null default 0;

create table if not exists public.matchmaking_queue (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  mode text not null check (mode in ('duelo','mesa')),
  joined_at timestamptz not null default now(),
  seen_at timestamptz not null default now(),
  room_id uuid references public.rooms(id) on delete cascade
);
-- Sem policies: a fila só é acessada pelas funções abaixo.
alter table public.matchmaking_queue enable row level security;

-- O aparelho chama esta função a cada 2 segundos enquanto procura.
-- duelo: 2 jogadores. mesa: 4 jogadores, ou 2-3 se alguém já esperou 20 segundos.
create or replace function public.find_match(p_mode text)
returns table(match_room_id uuid, waiting integer)
language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  q public.matchmaking_queue%rowtype;
  others uuid[];
  oldest timestamptz;
  new_room uuid;
  new_code text;
begin
  if me is null then raise exception 'Faça login primeiro.'; end if;
  if p_mode is null or p_mode not in ('duelo','mesa') then raise exception 'Modo de jogo inválido.'; end if;
  perform pg_advisory_xact_lock(hashtext('conexao_matchmaking'));

  select * into q from public.matchmaking_queue where user_id=me;
  -- Já tem partida formada (ou a página foi recarregada no meio dela): volta para ela.
  if q.room_id is not null and exists(
    select 1 from public.rooms r join public.room_players rp on rp.room_id=r.id
    where r.id=q.room_id and r.status='playing' and rp.user_id=me
  ) then
    return query select q.room_id, 0;
    return;
  end if;

  insert into public.matchmaking_queue as mq(user_id,mode) values(me,p_mode)
  on conflict (user_id) do update set
    joined_at = case when mq.room_id is null and mq.mode=excluded.mode and mq.seen_at > now()-interval '10 seconds'
                     then mq.joined_at else now() end,
    mode=excluded.mode, seen_at=now(), room_id=null;

  -- Só conta quem continua com a página aberta.
  select array_agg(x.user_id), min(x.joined_at) into others, oldest from (
    select w.user_id, w.joined_at from public.matchmaking_queue w
    where w.mode=p_mode and w.room_id is null and w.user_id<>me and w.seen_at > now()-interval '10 seconds'
    order by w.joined_at limit (case when p_mode='duelo' then 1 else 3 end)
  ) x;
  select least(oldest, w.joined_at) into oldest from public.matchmaking_queue w where w.user_id=me;

  if coalesce(cardinality(others),0) = 0
     or (p_mode='mesa' and cardinality(others) < 3 and oldest > now()-interval '20 seconds') then
    return query select null::uuid, coalesce(cardinality(others),0)+1;
    return;
  end if;

  loop
    new_code := upper(substr(md5(random()::text || clock_timestamp()::text || me::text),1,6));
    exit when not exists(select 1 from public.rooms where code=new_code);
  end loop;
  insert into public.rooms(code,host_id,max_players,matchmade)
  values(new_code,me,cardinality(others)+1,true) returning id into new_room;
  insert into public.room_players(room_id,user_id,seat)
  select new_room, u, (row_number() over (order by random()))::int from unnest(others||me) u;
  update public.matchmaking_queue w set room_id=new_room where w.user_id=any(others||me);
  perform public.start_game(new_room);
  return query select new_room, 0;
end $$;

-- Tira um jogador da partida rápida; os outros continuam. Uso interno.
create or replace function public.remove_match_player(p_room_id uuid, p_user_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  gs public.game_states%rowtype;
  s integer; n integer; k integer := 0;
  nxt uuid; rec record;
begin
  select * into gs from public.game_states where room_id=p_room_id for update;
  select seat into s from public.room_players where room_id=p_room_id and user_id=p_user_id;
  if s is null then return; end if;
  delete from public.matchmaking_queue where user_id=p_user_id and room_id=p_room_id;
  select count(*) into n from public.room_players where room_id=p_room_id;
  if n=1 then delete from public.rooms where id=p_room_id; return; end if;

  if gs.status='playing' then
    nxt := gs.current_turn;
    if nxt=p_user_id then
      select user_id into nxt from public.room_players
      where room_id=p_room_id and seat=((s-1+gs.direction+n)%n)+1;
    end if;
    update public.game_states set current_turn=nxt, updated_at=now(),
      draw_pile=draw_pile||coalesce((select hand from public.player_hands where room_id=p_room_id and user_id=p_user_id),'[]'::jsonb),
      status=case when n=2 then 'finished' else status end
    where room_id=p_room_id;
    if n=2 then update public.rooms set status='finished' where id=p_room_id; end if;
  end if;

  delete from public.player_hands where room_id=p_room_id and user_id=p_user_id;
  delete from public.room_players where room_id=p_room_id and user_id=p_user_id;
  for rec in select user_id from public.room_players where room_id=p_room_id order by seat loop
    k := k+1;
    update public.room_players set seat=k where room_id=p_room_id and user_id=rec.user_id and seat<>k;
    if k=1 then update public.rooms set host_id=rec.user_id where id=p_room_id and host_id=p_user_id; end if;
  end loop;
end $$;

create or replace function public.cancel_match()
returns void language plpgsql security definer set search_path = public as $$
declare r uuid;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  perform pg_advisory_xact_lock(hashtext('conexao_matchmaking'));
  delete from public.matchmaking_queue where user_id=auth.uid() returning room_id into r;
  -- A partida se formou no instante do cancelamento: libera os outros.
  if r is not null and exists(select 1 from public.rooms where id=r and matchmade and status='playing') then
    perform public.remove_match_player(r, auth.uid());
  end if;
end $$;

-- Vez parada por 45 segundos: passa. Na segunda seguida, o jogador sai da partida.
create or replace function public.skip_idle_turn(p_room_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare gs public.game_states%rowtype; s integer; n integer; strikes integer;
begin
  if not public.is_room_member(p_room_id) then raise exception 'Você não está nessa sala.'; end if;
  if not exists(select 1 from public.rooms where id=p_room_id and matchmade) then return; end if;
  select * into gs from public.game_states where room_id=p_room_id for update;
  if not found or gs.status<>'playing' or gs.updated_at > now()-interval '45 seconds' then return; end if;
  update public.room_players set idle_strikes=idle_strikes+1
  where room_id=p_room_id and user_id=gs.current_turn returning seat,idle_strikes into s,strikes;
  if strikes>=2 then perform public.remove_match_player(p_room_id,gs.current_turn); return; end if;
  select count(*) into n from public.room_players where room_id=p_room_id;
  update public.game_states set updated_at=now(), current_turn=(
    select user_id from public.room_players where room_id=p_room_id and seat=((s-1+gs.direction+n)%n)+1)
  where room_id=p_room_id;
end $$;

-- Jogou ou comprou: zera a contagem de ausência.
create or replace function public.reset_idle_strikes()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.user_id=auth.uid() then
    update public.room_players set idle_strikes=0
    where room_id=new.room_id and user_id=new.user_id and idle_strikes<>0;
  end if;
  return null;
end $$;
drop trigger if exists player_hands_reset_idle on public.player_hands;
create trigger player_hands_reset_idle after update on public.player_hands
for each row execute function public.reset_idle_strikes();

-- Igual a salas.sql, mas sair de uma partida rápida não derruba a partida dos outros.
create or replace function public.close_room(p_room_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r public.rooms%rowtype; rec record; k integer := 0;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  if exists(select 1 from public.rooms where id=p_room_id and matchmade) then
    perform public.remove_match_player(p_room_id, auth.uid());
    return;
  end if;
  select * into r from public.rooms where id=p_room_id for update;
  if not found then return; end if;
  if not exists(select 1 from public.room_players where room_id=p_room_id and user_id=auth.uid()) and r.host_id<>auth.uid() then
    raise exception 'Você não está nessa sala.';
  end if;
  if r.host_id=auth.uid() or r.status='playing' then
    delete from public.rooms where id=p_room_id;
    return;
  end if;
  delete from public.room_players where room_id=p_room_id and user_id=auth.uid();
  delete from public.player_hands where room_id=p_room_id and user_id=auth.uid();
  if r.status='waiting' then
    for rec in select user_id from public.room_players where room_id=p_room_id order by seat loop
      k := k+1;
      update public.room_players set seat=k where room_id=p_room_id and user_id=rec.user_id and seat<>k;
    end loop;
  end if;
end $$;

revoke execute on function public.remove_match_player(uuid,uuid), public.reset_idle_strikes() from public, anon, authenticated;
revoke execute on function public.find_match(text), public.cancel_match(), public.skip_idle_turn(uuid), public.close_room(uuid) from public, anon;
grant execute on function public.find_match(text), public.cancel_match(), public.skip_idle_turn(uuid), public.close_room(uuid) to authenticated;
notify pgrst, 'reload schema';
