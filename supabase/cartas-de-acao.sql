-- Conexão Musical: soma pela duração + cartas de ação.
-- Cole tudo no Supabase SQL Editor, clique em Run e depois crie uma sala NOVA.

alter table public.game_states
  add column if not exists target_value numeric not null default 1;
alter table public.game_states alter column target_value type numeric;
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
  card_number integer;
  card_kind text;
  card_label text;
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
    for i in 1..8 loop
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
    for i in 1..(case when card_id in ('plus3','plus4') then 3 else 4 end) loop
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
  chosen jsonb;
  remaining jsonb;
  last_card jsonb;
  kind text;
  total numeric;
  new_target numeric;
  new_direction integer;
  my_seat integer;
  next_seat integer;
  players integer;
  victim uuid;
  amount integer;
  figure_value numeric;
  i integer;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  if p_card_uids is null or cardinality(p_card_uids)=0 then raise exception 'Selecione pelo menos uma carta.'; end if;
  if cardinality(p_card_uids) <> (select count(distinct x) from unnest(p_card_uids) x) then
    raise exception 'Você selecionou a mesma carta mais de uma vez.';
  end if;
  select * into gs from public.game_states where room_id=p_room_id for update;
  if not found or gs.status <> 'playing' then raise exception 'Partida não está ativa.'; end if;
  if gs.current_turn <> auth.uid() then raise exception 'Ainda não é sua vez.'; end if;
  select hand into h from public.player_hands where room_id=p_room_id and user_id=auth.uid() for update;

  select coalesce(jsonb_agg(value order by ord) filter (where value->>'uid'=any(p_card_uids)),'[]'::jsonb),
         coalesce(jsonb_agg(value order by ord) filter (where not (value->>'uid'=any(p_card_uids))),'[]'::jsonb)
  into chosen, remaining
  from jsonb_array_elements(h) with ordinality as t(value,ord);
  if jsonb_array_length(chosen) <> cardinality(p_card_uids) then raise exception 'Uma das cartas não está na sua mão.'; end if;

  -- Se houver Fermata, ela manda na jogada e fica por cima na mesa.
  select value->>'type' into kind from jsonb_array_elements(chosen)
  where value->>'type' in ('reverse','skip','discard','draw','wild')
  order by (value->>'type'='discard') desc, (value->>'type'='wild') desc limit 1;
  if kind='discard' then
    select jsonb_agg(value order by (value->>'type'='discard') nulls first) into chosen
    from jsonb_array_elements(chosen);
  end if;
  last_card := chosen->(jsonb_array_length(chosen)-1);
  new_direction := gs.direction;

  if kind is null then
    select sum((value->>'value')::numeric) into total from jsonb_array_elements(chosen);
    if gs.target_value = 0 then
      if jsonb_array_length(chosen) <> 1 then raise exception 'Mesa livre: jogue uma carta só.'; end if;
    elsif total <> gs.target_value then raise exception 'As cartas escolhidas não têm a mesma duração da carta da mesa.'; end if;
    new_target := (last_card->>'value')::numeric;
  elsif kind='wild' then
    -- Bequadro: só quando nenhuma soma de figuras serve. A figura escolhida vira a carta da mesa.
    total := 0;
    for figure_value in
      select (value->>'value')::numeric from jsonb_array_elements(h) where value->>'type'='figure' order by 1 desc
    loop
      if total + figure_value <= gs.target_value then total := total + figure_value; end if;
    end loop;
    if total = gs.target_value and (gs.target_value > 0 or exists(select 1 from jsonb_array_elements(h) where value->>'type'='figure')) then
      raise exception 'Você ainda tem jogada com as figuras. O Bequadro é só para quando não tiver.';
    end if;
    if exists(select 1 from jsonb_array_elements(h) where value->>'type'='figure') then
      if jsonb_array_length(chosen) <> 2 or not exists(select 1 from jsonb_array_elements(chosen) where value->>'type'='figure') then
        raise exception 'Jogue o Bequadro junto com uma figura, que vai virar a carta da mesa.';
      end if;
      select jsonb_agg(value order by (value->>'type'='figure')) into chosen from jsonb_array_elements(chosen);
      last_card := chosen->1;
      new_target := (last_card->>'value')::numeric;
    else
      if jsonb_array_length(chosen) <> 1 then raise exception 'Jogue o Bequadro sozinho.'; end if;
      new_target := 1;
    end if;
  elsif kind='discard' then
    if jsonb_array_length(chosen) <> 2 and not (jsonb_array_length(h)=1) then
      raise exception 'Com a Fermata, escolha mais uma carta para descartar.';
    end if;
    new_target := 0; -- carta de ação deixa a mesa livre
  else
    if jsonb_array_length(chosen) <> 1 then raise exception 'Jogue a carta de ação sozinha.'; end if;
    new_target := 0; -- carta de ação deixa a mesa livre
    if kind='reverse' then new_direction := -gs.direction; end if;
  end if;

  update public.player_hands set hand=remaining where room_id=p_room_id and user_id=auth.uid();
  gs.discard_pile := gs.discard_pile || chosen;

  select seat into my_seat from public.room_players where room_id=p_room_id and user_id=auth.uid();
  select count(*) into players from public.room_players where room_id=p_room_id;
  next_seat := ((my_seat - 1 + new_direction + players) % players) + 1;
  if kind='skip' then next_seat := ((next_seat - 1 + new_direction + players) % players) + 1; end if;
  select user_id into victim from public.room_players where room_id=p_room_id and seat=next_seat;

  if kind='draw' and jsonb_array_length(remaining)>0 then
    amount := (last_card->>'amount')::integer;
    for i in 1..amount loop
      if jsonb_array_length(gs.draw_pile)=0 then
        select coalesce(jsonb_agg(value order by random()),'[]'::jsonb) into gs.draw_pile
        from jsonb_array_elements(gs.discard_pile - (jsonb_array_length(gs.discard_pile)-1));
        gs.discard_pile := jsonb_build_array(gs.discard_pile->(jsonb_array_length(gs.discard_pile)-1));
      end if;
      exit when jsonb_array_length(gs.draw_pile)=0;
      update public.player_hands set hand=hand||jsonb_build_array(gs.draw_pile->0) where room_id=p_room_id and user_id=victim;
      gs.draw_pile := gs.draw_pile - 0;
    end loop;
  end if;

  update public.game_states
  set draw_pile=gs.draw_pile, discard_pile=gs.discard_pile, target_value=new_target,
      direction=new_direction, -- quem compra (+2, +3, +4) perde a vez
      current_turn=case when kind='draw' then
        (select user_id from public.room_players where room_id=p_room_id and seat=((next_seat - 1 + new_direction + players) % players) + 1)
        else victim end, updated_at=now(),
      status=case when jsonb_array_length(remaining)=0 then 'finished' else 'playing' end
  where room_id=p_room_id;
  if jsonb_array_length(remaining)=0 then
    update public.rooms set status='finished' where id=p_room_id;
  end if;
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
  total numeric;
  card_value numeric;
  has_match boolean := false;
  i integer;
  s integer;
  next_seat integer;
  next_player uuid;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  select * into gs from public.game_states where room_id=p_room_id for update;
  if not found or gs.status <> 'playing' or gs.current_turn <> auth.uid() then raise exception 'Não é sua vez.'; end if;
  if jsonb_array_length(gs.draw_pile)=0 then
    select coalesce(jsonb_agg(value order by random()),'[]'::jsonb) into gs.draw_pile
    from jsonb_array_elements(gs.discard_pile - (jsonb_array_length(gs.discard_pile)-1));
    if jsonb_array_length(gs.draw_pile)=0 then raise exception 'O monte acabou.'; end if;
    update public.game_states
    set discard_pile=jsonb_build_array(gs.discard_pile->(jsonb_array_length(gs.discard_pile)-1))
    where room_id=p_room_id;
  end if;
  select hand into h from public.player_hands where room_id=p_room_id and user_id=auth.uid() for update;
  new_hand := h || jsonb_build_array(gs.draw_pile->0);
  update public.player_hands set hand=new_hand where room_id=p_room_id and user_id=auth.uid();
  update public.game_states set draw_pile=gs.draw_pile-0,updated_at=now() where room_id=p_room_id;

  -- Há jogada possível? Como cada figura vale o dobro da seguinte,
  -- basta somar da maior para a menor sem passar da carta da mesa.
  total := 0;
  for card_value in
    select (value->>'value')::numeric from jsonb_array_elements(new_hand) order by 1 desc
  loop
    if total + card_value <= gs.target_value then total := total + card_value; end if;
  end loop;
  has_match := total = gs.target_value or exists(
    select 1 from jsonb_array_elements(new_hand) where value->>'type' in ('reverse','skip','discard','draw','wild'));

  if not has_match then
    select seat into s from public.room_players where room_id=p_room_id and user_id=auth.uid();
    select count(*) into i from public.room_players where room_id=p_room_id;
    next_seat := ((s - 1 + gs.direction + i) % i) + 1;
    select user_id into next_player from public.room_players where room_id=p_room_id and seat=next_seat;
    update public.game_states set current_turn=next_player,updated_at=now() where room_id=p_room_id;
  end if;
end;
$$;

grant execute on function public.start_game(uuid) to authenticated;
grant execute on function public.play_game_cards(uuid,text[]) to authenticated;
grant execute on function public.draw_game_card(uuid) to authenticated;
