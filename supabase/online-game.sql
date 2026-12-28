-- Conexão Musical: partida online com mãos privadas e ações validadas no banco.
-- Execute este arquivo DEPOIS de schema.sql no Supabase SQL Editor.

create table if not exists public.game_states (
  room_id uuid primary key references public.rooms(id) on delete cascade,
  draw_pile jsonb not null default '[]'::jsonb,
  discard_pile jsonb not null default '[]'::jsonb,
  current_turn uuid references public.profiles(id),
  direction integer not null default 1 check (direction in (-1,1)),
  status text not null default 'playing' check (status in ('playing','finished')),
  updated_at timestamptz not null default now()
);

create table if not exists public.player_hands (
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  hand jsonb not null default '[]'::jsonb,
  primary key (room_id,user_id)
);

alter table public.game_states enable row level security;
alter table public.player_hands enable row level security;

drop policy if exists "Room members read game state" on public.game_states;
create policy "Room members read game state"
on public.game_states for select to authenticated
using (public.is_room_member(room_id));

drop policy if exists "Players read only their own hand" on public.player_hands;
create policy "Players read only their own hand"
on public.player_hands for select to authenticated
using (user_id = auth.uid() and public.is_room_member(room_id));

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
  card record;
  top_card jsonb;
  next_player uuid;
  card_id text;
  card_name text;
  card_symbol text;
  card_color text;
  card_type text;
  card_amount integer;
  i integer;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  select host_id into room_host from public.rooms where id=p_room_id for update;
  if room_host is null or room_host <> auth.uid() then raise exception 'Somente quem criou a sala pode iniciar.'; end if;
  if (select count(*) from public.room_players where room_id=p_room_id) < 2 then raise exception 'A sala precisa de pelo menos 2 jogadores.'; end if;
  if exists(select 1 from public.game_states where room_id=p_room_id) then raise exception 'A partida já foi iniciada.'; end if;

  select array_agg(user_id order by seat) into player_ids from public.room_players where room_id=p_room_id;
  foreach card_id in array array['semi','min','semn','col','semicol','fusa','sfusa'] loop
    card_name := case card_id when 'semi' then 'SEMIBREVE' when 'min' then 'MÍNIMA' when 'semn' then 'SEMÍNIMA' when 'col' then 'COLCHEIA' when 'semicol' then 'SEMICOLCHEIA' when 'fusa' then 'FUSA' else 'SEMIFUSA' end;
    card_symbol := case card_id when 'semi' then '𝅝' when 'min' then '𝅗𝅥' when 'semn' then '𝅘𝅥' when 'col' then '𝅘𝅥𝅮' when 'semicol' then '𝅘𝅥𝅯' when 'fusa' then '𝅘𝅥𝅰' else '𝅘𝅥𝅱' end;
    card_color := case card_id when 'semi' then 'blue' when 'min' then 'yellow' when 'semn' then 'green' when 'col' then 'orange' when 'semicol' then 'red' when 'fusa' then 'purple' else 'orange' end;
    for i in 1..8 loop
      deck := deck || jsonb_build_array(jsonb_build_object('uid',gen_random_uuid()::text,'id',card_id,'name',card_name,'symbol',card_symbol,'color',card_color,'short',case card_id when 'semi' then '1' when 'min' then '2' when 'semn' then '4' when 'col' then '8' when 'semicol' then '16' when 'fusa' then '32' else '64' end,'type',null));
    end loop;
  end loop;
  for card in select * from (values
    ('fermata','FERMATA','𝄐','black','discard',0,'AÇÃO'),
    ('coda','CODA','𝄌','black','skip',0,'AÇÃO'),
    ('segn','DAL SEGNO','𝄋','black','reverse',0,'AÇÃO'),
    ('plus2','COMPASSO BINÁRIO','2/4','black','draw',2,'+2'),
    ('plus3','COMPASSO TERNÁRIO','3/4','black','draw',3,'+3'),
    ('plus4','COMPASSO QUATERNÁRIO','4/4','black','draw',4,'+4')
  ) as s(id,name,symbol,color,kind,amount,short) loop
    for i in 1..2 loop
      deck := deck || jsonb_build_array(jsonb_build_object('uid',gen_random_uuid()::text,'id',card.id,'name',card.name,'symbol',card.symbol,'color',card.color,'type',card.kind,'amount',card.amount,'short',card.short));
    end loop;
  end loop;

  select jsonb_agg(value order by random()) into deck from jsonb_array_elements(deck);
  foreach next_player in array player_ids loop
    hand_cards := '[]'::jsonb;
    for i in 1..7 loop
      hand_cards := hand_cards || jsonb_build_array(deck->0);
      deck := deck - 0;
    end loop;
    insert into public.player_hands(room_id,user_id,hand) values(p_room_id,next_player,hand_cards);
  end loop;
  -- Primeira carta da mesa é sempre uma figura musical normal.
  top_card := deck->0;
  if top_card->>'type' is not null then
    select value into top_card from jsonb_array_elements(deck) where value->>'type' is null limit 1;
    deck := (select jsonb_agg(value) from jsonb_array_elements(deck) where value->>'uid' <> top_card->>'uid');
  else
    deck := deck - 0;
  end if;
  insert into public.game_states(room_id,draw_pile,discard_pile,current_turn)
  values(p_room_id,coalesce(deck,'[]'::jsonb),jsonb_build_array(top_card),player_ids[1]);
  update public.rooms set status='playing' where id=p_room_id;
end;
$$;

create or replace function public.play_game_card(p_room_id uuid,p_card_uid text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  gs public.game_states%rowtype;
  h jsonb;
  chosen jsonb;
  top_card jsonb;
  remaining jsonb;
  target uuid;
  target_seat integer;
  current_seat integer;
  player_count integer;
  new_direction integer;
  draw_count integer := 0;
  i integer;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  select * into gs from public.game_states where room_id=p_room_id for update;
  if not found or gs.status <> 'playing' then raise exception 'Partida não está ativa.'; end if;
  if gs.current_turn <> auth.uid() then raise exception 'Ainda não é sua vez.'; end if;
  select hand into h from public.player_hands where room_id=p_room_id and user_id=auth.uid() for update;
  select value into chosen from jsonb_array_elements(h) where value->>'uid'=p_card_uid;
  if chosen is null then raise exception 'Carta não encontrada na sua mão.'; end if;
  top_card := gs.discard_pile->(jsonb_array_length(gs.discard_pile)-1);
  if chosen->>'type' is null and chosen->>'id' <> top_card->>'id' and chosen->>'color' <> top_card->>'color' then
    raise exception 'Essa carta não combina com a mesa.';
  end if;
  select coalesce(jsonb_agg(value),'[]'::jsonb) into remaining from jsonb_array_elements(h) where value->>'uid' <> p_card_uid;
  update public.player_hands set hand=remaining where room_id=p_room_id and user_id=auth.uid();
  update public.game_states set discard_pile=discard_pile||jsonb_build_array(chosen),updated_at=now() where room_id=p_room_id;
  if jsonb_array_length(remaining)=0 then
    update public.game_states set status='finished' where room_id=p_room_id;
    update public.rooms set status='finished' where id=p_room_id;
    return;
  end if;

  select seat into current_seat from public.room_players where room_id=p_room_id and user_id=auth.uid();
  select count(*) into player_count from public.room_players where room_id=p_room_id;
  new_direction := gs.direction;
  if chosen->>'type'='reverse' then new_direction := -gs.direction; end if;
  target_seat := ((current_seat - 1 + new_direction + player_count) % player_count) + 1;
  if chosen->>'type'='skip' then target_seat := ((target_seat - 1 + new_direction + player_count) % player_count) + 1; end if;
  select user_id into target from public.room_players where room_id=p_room_id and seat=target_seat;
  if chosen->>'type'='draw' then
    draw_count := coalesce((chosen->>'amount')::integer,0);
    for i in 1..draw_count loop
      if jsonb_array_length(gs.draw_pile)>0 then
        update public.player_hands set hand=hand||jsonb_build_array(gs.draw_pile->0) where room_id=p_room_id and user_id=target;
        gs.draw_pile := gs.draw_pile - 0;
      end if;
    end loop;
  end if;
  update public.game_states set current_turn=target,direction=new_direction,draw_pile=gs.draw_pile,updated_at=now() where room_id=p_room_id;
end;
$$;

create or replace function public.draw_game_card(p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare gs public.game_states%rowtype;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  select * into gs from public.game_states where room_id=p_room_id for update;
  if not found or gs.status <> 'playing' or gs.current_turn <> auth.uid() then raise exception 'Não é sua vez.'; end if;
  if jsonb_array_length(gs.draw_pile)=0 then raise exception 'O monte acabou.'; end if;
  update public.player_hands set hand=hand||jsonb_build_array(gs.draw_pile->0) where room_id=p_room_id and user_id=auth.uid();
  update public.game_states set draw_pile=draw_pile-0,updated_at=now() where room_id=p_room_id;
end;
$$;

create or replace function public.pass_game_turn(p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare gs public.game_states%rowtype; s integer; n integer; target uuid;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  select * into gs from public.game_states where room_id=p_room_id for update;
  if not found or gs.status <> 'playing' or gs.current_turn <> auth.uid() then raise exception 'Não é sua vez.'; end if;
  select seat into s from public.room_players where room_id=p_room_id and user_id=auth.uid();
  select count(*) into n from public.room_players where room_id=p_room_id;
  s := ((s - 1 + gs.direction + n) % n) + 1;
  select user_id into target from public.room_players where room_id=p_room_id and seat=s;
  update public.game_states set current_turn=target,updated_at=now() where room_id=p_room_id;
end;
$$;

grant execute on function public.start_game(uuid) to authenticated;
grant execute on function public.play_game_card(uuid,text) to authenticated;
grant execute on function public.draw_game_card(uuid) to authenticated;
grant execute on function public.pass_game_turn(uuid) to authenticated;

do $$
begin
  alter publication supabase_realtime add table public.game_states;
exception when duplicate_object then null;
end $$;
do $$
begin
  alter publication supabase_realtime add table public.player_hands;
exception when duplicate_object then null;
end $$;
