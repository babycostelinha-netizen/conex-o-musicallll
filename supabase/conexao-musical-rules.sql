-- Regras oficiais do Conexão Musical: 12 cartas, equivalência por soma e sem cartas de ação.
-- Execute este arquivo UMA VEZ no Supabase SQL Editor, depois de online-game.sql.

alter table public.game_states
  add column if not exists target_value integer not null default 1;

alter table public.game_states alter column target_value set default 1;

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
  card_value integer;
  i integer;
  p uuid;
  top_card jsonb;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  select host_id into room_host from public.rooms where id=p_room_id for update;
  if room_host is null or room_host <> auth.uid() then raise exception 'Somente quem criou a sala pode iniciar.'; end if;
  if (select count(*) from public.room_players where room_id=p_room_id) < 2 then raise exception 'A sala precisa de pelo menos 2 jogadores.'; end if;
  if exists(select 1 from public.game_states where room_id=p_room_id) then raise exception 'A partida já foi iniciada.'; end if;

  select array_agg(user_id order by seat) into player_ids
  from public.room_players where room_id=p_room_id;

  for card_id, card_name, card_symbol, card_color, card_value in
    select * from (values
      ('semibreve','SEMIBREVE','𝅝','blue',1),
      ('minima','MÍNIMA','𝅗𝅥','yellow',2),
      ('seminima','SEMÍNIMA','𝅘𝅥','green',4),
      ('colcheia','COLCHEIA','𝅘𝅥𝅮','orange',8),
      ('semicolcheia','SEMICOLCHEIA','𝅘𝅥𝅯','red',16),
      ('fusa','FUSA','𝅘𝅥𝅰','purple',32),
      ('semifusa','SEMIFUSA','𝅘𝅥𝅱','orange',64)
    ) as figures(id,name,symbol,color,value)
  loop
    for i in 1..8 loop
      deck := deck || jsonb_build_array(jsonb_build_object(
        'uid',gen_random_uuid()::text,'id',card_id,'name',card_name,
        'symbol',card_symbol,'color',card_color,'short',card_value::text,
        'value',card_value,'type','figure'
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
    for i in 1..12 loop
      hand_cards := hand_cards || jsonb_build_array(deck->0);
      deck := deck - 0;
    end loop;
    insert into public.player_hands(room_id,user_id,hand)
    values(p_room_id,p,hand_cards);
  end loop;

  insert into public.game_states(room_id,draw_pile,discard_pile,current_turn,target_value)
  values(p_room_id,coalesce(deck,'[]'::jsonb),jsonb_build_array(top_card),player_ids[1],1);
  update public.rooms set status='playing' where id=p_room_id;
end;
$$;

create or replace function public.play_game_cards(p_room_id uuid,p_card_uids text[])
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  gs public.game_states%rowtype;
  h jsonb;
  chosen jsonb := '[]'::jsonb;
  remaining jsonb;
  c jsonb;
  last_card jsonb;
  total integer := 0;
  found_count integer := 0;
  current_seat integer;
  target_seat integer;
  player_count integer;
  target uuid;
  i integer;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  if p_card_uids is null or cardinality(p_card_uids)=0 then raise exception 'Selecione pelo menos uma carta.'; end if;
  select * into gs from public.game_states where room_id=p_room_id for update;
  if not found or gs.status <> 'playing' then raise exception 'Partida não está ativa.'; end if;
  if gs.current_turn <> auth.uid() then raise exception 'Ainda não é sua vez.'; end if;
  select hand into h from public.player_hands where room_id=p_room_id and user_id=auth.uid() for update;

  if cardinality(p_card_uids) <> (select count(distinct x) from unnest(p_card_uids) x) then
    raise exception 'Você selecionou a mesma carta mais de uma vez.';
  end if;

  for i in 1..jsonb_array_length(h) loop
    c := h->(i-1);
    if c->>'uid' = any(p_card_uids) then
      chosen := chosen || jsonb_build_array(c);
      total := total + coalesce((c->>'value')::integer,0);
      found_count := found_count + 1;
    end if;
  end loop;
  if found_count <> cardinality(p_card_uids) then raise exception 'Uma das cartas não está na sua mão.'; end if;
  if total <> gs.target_value then
    raise exception 'A soma das cartas precisa ser exatamente %.',gs.target_value;
  end if;

  -- A última carta da combinação passa a ser a carta de referência da próxima rodada.
  last_card := chosen->(jsonb_array_length(chosen)-1);

  select coalesce(jsonb_agg(value),'[]'::jsonb) into remaining
  from jsonb_array_elements(h)
  where not (value->>'uid'=any(p_card_uids));

  update public.player_hands set hand=remaining where room_id=p_room_id and user_id=auth.uid();
  update public.game_states
  set discard_pile=discard_pile||chosen,
      target_value=(last_card->>'value')::integer,
      updated_at=now()
  where room_id=p_room_id;

  if jsonb_array_length(remaining)=0 then
    update public.game_states set status='finished' where room_id=p_room_id;
    update public.rooms set status='finished' where id=p_room_id;
    return;
  end if;

  select seat into current_seat from public.room_players where room_id=p_room_id and user_id=auth.uid();
  select count(*) into player_count from public.room_players where room_id=p_room_id;
  target_seat := (current_seat % player_count) + 1;
  select user_id into target from public.room_players where room_id=p_room_id and seat=target_seat;
  update public.game_states set current_turn=target,updated_at=now() where room_id=p_room_id;
end;
$$;

create or replace function public.draw_game_card(p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  gs public.game_states%rowtype;
  h jsonb;
  new_hand jsonb;
  n integer;
  mask integer;
  total integer;
  has_match boolean := false;
  i integer;
  s integer;
  next_seat integer;
  next_player uuid;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  select * into gs from public.game_states where room_id=p_room_id for update;
  if not found or gs.status <> 'playing' or gs.current_turn <> auth.uid() then raise exception 'Não é sua vez.'; end if;
  if jsonb_array_length(gs.draw_pile)=0 then raise exception 'O monte acabou.'; end if;
  select hand into h from public.player_hands where room_id=p_room_id and user_id=auth.uid() for update;
  new_hand := h || jsonb_build_array(gs.draw_pile->0);
  update public.player_hands set hand=new_hand where room_id=p_room_id and user_id=auth.uid();
  update public.game_states set draw_pile=draw_pile-0,updated_at=now() where room_id=p_room_id;

  n := jsonb_array_length(new_hand);
  -- Procura qualquer combinação cuja soma corresponda à carta inicial.
  for mask in 1..((1 << n)-1) loop
    total := 0;
    for i in 1..n loop
      if (mask & (1 << (i-1))) <> 0 then
        total := total + coalesce(((new_hand->(i-1))->>'value')::integer,0);
      end if;
    end loop;
    if total=gs.target_value then has_match := true; exit; end if;
  end loop;

  if not has_match then
    select seat into s from public.room_players where room_id=p_room_id and user_id=auth.uid();
    select count(*) into i from public.room_players where room_id=p_room_id;
    next_seat := (s % i) + 1;
    select user_id into next_player from public.room_players where room_id=p_room_id and seat=next_seat;
    update public.game_states set current_turn=next_player,updated_at=now() where room_id=p_room_id;
  end if;
end;
$$;

grant execute on function public.start_game(uuid) to authenticated;
grant execute on function public.play_game_cards(uuid,text[]) to authenticated;
grant execute on function public.draw_game_card(uuid) to authenticated;
