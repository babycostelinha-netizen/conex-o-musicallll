-- Conexão Musical: mesas de até 10 pessoas, desafio do dia e conquistas.
-- Execute depois de placar-e-revanche.sql. Pode ser executado de novo sem problema.

alter table public.rooms drop constraint if exists rooms_max_players_check;
alter table public.rooms add constraint rooms_max_players_check check (max_players between 2 and 10);
alter table public.room_players drop constraint if exists room_players_seat_check;
alter table public.room_players add constraint room_players_seat_check check (seat between 1 and 10);
alter table public.rooms add column if not exists turn_seconds integer;

create or replace function public.create_game_room(p_max_players integer default 10)
returns table(room_id uuid, room_code text)
language plpgsql
security definer
set search_path = public
as $$
declare
  new_room_id uuid;
  new_code text;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  if p_max_players < 2 or p_max_players > 10 then raise exception 'A sala aceita de 2 a 10 jogadores.'; end if;

  loop
    -- md5 produz hexadecimal sem depender de gen_random_bytes/pgcrypto.
    new_code := upper(substr(md5(random()::text || clock_timestamp()::text || auth.uid()::text), 1, 6));
    exit when not exists (select 1 from public.rooms where code = new_code);
  end loop;

  insert into public.rooms(code, host_id, max_players)
  values(new_code, auth.uid(), p_max_players)
  returning id into new_room_id;

  insert into public.room_players(room_id, user_id, seat)
  values(new_room_id, auth.uid(), 1);

  return query select new_room_id, new_code;
end;
$$;

create or replace function public.start_game(p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  room_host uuid;
  player_ids uuid[];
  deck jsonb := '[]'::jsonb;
  hand_cards jsonb;
  card_id text;
  card_name text;
  card_symbol text;
  card_color text;
  card_number integer;
  card_kind text;
  card_label text;
  i integer;
  p uuid;
  top_card jsonb;
  people integer;
  decks integer;
  hand_size integer;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  select host_id into room_host from public.rooms where id=p_room_id for update;
  if room_host is null or room_host <> auth.uid() then raise exception 'Somente quem criou a sala pode iniciar.'; end if;
  if (select count(*) from public.room_players where room_id=p_room_id) < 2 then raise exception 'A sala precisa de pelo menos 2 jogadores.'; end if;
  if exists(select 1 from public.game_states where room_id=p_room_id) then raise exception 'A partida já foi iniciada.'; end if;

  select array_agg(user_id order by seat) into player_ids
  from public.room_players where room_id=p_room_id;
  -- Mesa grande: dois baralhos e mão menor, para a partida não se arrastar.
  people := cardinality(player_ids);
  decks := case when people>=5 then 2 else 1 end;
  hand_size := case when people<=4 then 12 when people<=7 then 9 else 7 end;

  for card_id, card_name, card_symbol, card_color, card_number in
    select * from (values
      ('semibreve','SEMIBREVE','𝅝','blue',1),
      ('minima','MÍNIMA','𝅗𝅥','yellow',2),
      ('seminima','SEMÍNIMA','𝅘𝅥','green',4),
      ('colcheia','COLCHEIA','𝅘𝅥𝅮','orange',8),
      ('semicolcheia','SEMICOLCHEIA','𝅘𝅥𝅯','red',16),
      ('fusa','FUSA','𝅘𝅥𝅰','purple',32),
      ('semifusa','SEMIFUSA','𝅘𝅥𝅱','orange',64)
    ) as figures(id,name,symbol,color,number)
  loop
    for i in 1..8*decks loop
      deck := deck || jsonb_build_array(jsonb_build_object(
        'uid',gen_random_uuid()::text,'id',card_id,'name',card_name,
        'symbol',card_symbol,'color',card_color,'short',card_number::text,
        'value',1::numeric/card_number,'type','figure'
      ));
    end loop;
  end loop;

  for card_id, card_name, card_symbol, card_color, card_kind, card_number, card_label in
    select * from (values
      ('segno','DAL SIGNO','𝄋','black','reverse',0,'⇄'),
      ('coda','CODA','𝄌','black','skip',0,'PULA'),
      ('fermata','FERMATA','𝄐','black','discard',0,'-1'),
      ('plus2','COMPASSO BINÁRIO','2/4','black','draw',2,'+2'),
      ('plus3','COMPASSO TERNÁRIO','3/4','black','draw',3,'+3'),
      ('plus4','COMPASSO QUATERNÁRIO','4/4','black','draw',4,'+4'),
      ('bequadro','BEQUADRO','♮','black','wild',0,'♮')
    ) as actions(id,name,symbol,color,kind,amount,short)
  loop
    for i in 1..decks*(case when card_id in ('plus3','plus4') then 3 else 4 end) loop
      deck := deck || jsonb_build_array(jsonb_build_object(
        'uid',gen_random_uuid()::text,'id',card_id,'name',card_name,
        'symbol',card_symbol,'color',card_color,'short',card_label,
        'value',0,'type',card_kind,'amount',card_number
      ));
    end loop;
  end loop;

  select jsonb_agg(value order by random()) into deck
  from jsonb_array_elements(deck);

  -- A partida sempre começa com uma semibreve, que nesta regra vale 1.
  select value into top_card
  from jsonb_array_elements(deck)
  where value->>'id'='semibreve'
  limit 1;

  deck := (select coalesce(jsonb_agg(value),'[]'::jsonb)
           from jsonb_array_elements(deck)
           where value->>'uid' <> top_card->>'uid');

  foreach p in array player_ids loop
    hand_cards := '[]'::jsonb;
    for i in 1..hand_size loop
      hand_cards := hand_cards || jsonb_build_array(deck->0);
      deck := deck - 0;
    end loop;
    insert into public.player_hands(room_id,user_id,hand)
    values(p_room_id,p,hand_cards);
  end loop;

  insert into public.game_states(room_id,draw_pile,discard_pile,current_turn,target_value)
  values(p_room_id,coalesce(deck,'[]'::jsonb),jsonb_build_array(top_card),player_ids[1],1);
  update public.rooms set status='playing',
    turn_seconds=case when people<=3 then 40 when people<=6 then 30 else 20 end where id=p_room_id;
end;
$$;

-- mesa: começa com 10 pessoas, ou com quem estiver (2 ou mais) depois de 20 segundos.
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
    order by w.joined_at limit (case when p_mode='duelo' then 1 else 9 end)
  ) x;
  select least(oldest, w.joined_at) into oldest from public.matchmaking_queue w where w.user_id=me;

  if coalesce(cardinality(others),0) = 0
     or (p_mode='mesa' and cardinality(others) < 9 and oldest > now()-interval '20 seconds') then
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

-- O tempo da vez agora vale em toda sala. Só a partida rápida tira quem some duas vezes seguidas.
create or replace function public.skip_idle_turn(p_room_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare gs public.game_states%rowtype; r public.rooms%rowtype; s integer; n integer; strikes integer;
begin
  if not public.is_room_member(p_room_id) then raise exception 'Você não está nessa sala.'; end if;
  select * into r from public.rooms where id=p_room_id;
  if r.turn_seconds is null and not r.matchmade then return; end if;
  select * into gs from public.game_states where room_id=p_room_id for update;
  if not found or gs.status<>'playing' or gs.updated_at > now()-make_interval(secs => coalesce(r.turn_seconds,45)) then return; end if;
  update public.room_players set idle_strikes=idle_strikes+1
  where room_id=p_room_id and user_id=gs.current_turn returning seat,idle_strikes into s,strikes;
  if r.matchmade and strikes>=2 then perform public.remove_match_player(p_room_id,gs.current_turn); return; end if;
  select count(*) into n from public.room_players where room_id=p_room_id;
  update public.game_states set updated_at=now(), current_turn=(
    select user_id from public.room_players where room_id=p_room_id and seat=((s-1+gs.direction+n)%n)+1)
  where room_id=p_room_id;
end $$;

-- Sair de uma partida começada não derruba mais a partida dos outros, nem em sala com código.
create or replace function public.close_room(p_room_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r public.rooms%rowtype; rec record; k integer := 0;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  if exists(select 1 from public.rooms where id=p_room_id and (matchmade or status<>'waiting')) then
    perform public.remove_match_player(p_room_id, auth.uid());
    return;
  end if;
  select * into r from public.rooms where id=p_room_id for update;
  if not found then return; end if;
  if r.host_id=auth.uid() then delete from public.rooms where id=p_room_id; return; end if;
  if not exists(select 1 from public.room_players where room_id=p_room_id and user_id=auth.uid()) then
    raise exception 'Você não está nessa sala.';
  end if;
  delete from public.room_players where room_id=p_room_id and user_id=auth.uid();
  for rec in select user_id from public.room_players where room_id=p_room_id order by seat loop
    k := k+1;
    update public.room_players set seat=k where room_id=p_room_id and user_id=rec.user_id and seat<>k;
  end loop;
end $$;

-- Desafio do dia: uma tentativa por pessoa.
create table if not exists public.daily_results (
  day date not null,
  user_id uuid not null references public.profiles(id) on delete cascade,
  won boolean not null,
  moves integer not null check (moves between 1 and 300),
  created_at timestamptz not null default now(),
  primary key (day, user_id)
);
alter table public.daily_results enable row level security;
revoke all on public.daily_results from anon, authenticated;

create or replace function public.submit_daily(p_day date, p_won boolean, p_moves integer)
returns void language plpgsql security definer set search_path = public as $$
declare today date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  if p_day is null or p_day not in (today, today-1) then raise exception 'Esse desafio já acabou.'; end if;
  insert into public.daily_results(day,user_id,won,moves) values(p_day,auth.uid(),p_won,p_moves) on conflict do nothing;
end $$;

create or replace function public.daily_board(p_day date)
returns table(place integer, user_id uuid, display_name text, won boolean, moves integer)
language sql stable security definer set search_path = public as $$
  with o as (select d.*, (rank() over (order by d.won desc, case when d.won then d.moves end))::int pos from public.daily_results d where d.day=p_day)
  select o.pos, o.user_id, p.display_name, o.won, o.moves from o join public.profiles p on p.id=o.user_id
  where auth.uid() is not null and (o.pos<=20 or o.user_id=auth.uid()) order by o.pos, o.created_at limit 40;
$$;

-- Conquistas: cada um só lê e grava as próprias.
create table if not exists public.player_achievements (
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  code text not null check (code in ('primeira','online','grupo','cinco','dificil','limpo','desafio','meta')),
  created_at timestamptz not null default now(),
  primary key (user_id, code)
);
alter table public.player_achievements enable row level security;
revoke all on public.player_achievements from anon, authenticated;
grant select, insert on public.player_achievements to authenticated;
drop policy if exists "Players read own achievements" on public.player_achievements;
create policy "Players read own achievements" on public.player_achievements for select to authenticated using (user_id=auth.uid());
drop policy if exists "Players add own achievements" on public.player_achievements;
create policy "Players add own achievements" on public.player_achievements for insert to authenticated with check (user_id=auth.uid());

revoke execute on function public.create_game_room(integer), public.start_game(uuid), public.find_match(text), public.skip_idle_turn(uuid), public.close_room(uuid), public.submit_daily(date,boolean,integer), public.daily_board(date) from public, anon;
grant execute on function public.create_game_room(integer), public.start_game(uuid), public.find_match(text), public.skip_idle_turn(uuid), public.close_room(uuid), public.submit_daily(date,boolean,integer), public.daily_board(date) to authenticated;
notify pgrst, 'reload schema';
