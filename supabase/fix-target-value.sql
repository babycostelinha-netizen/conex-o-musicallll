-- Corrige o valor-alvo do Conexão Musical.
-- 1) Sincroniza partidas existentes com o valor da última carta da mesa.
-- 2) Depois de cada jogada, o próximo objetivo passa a ser o valor da última carta colocada.

update public.game_states
set target_value = (discard_pile -> (jsonb_array_length(discard_pile) - 1) ->> 'value')::integer,
    updated_at = now()
where jsonb_typeof(discard_pile) = 'array'
  and jsonb_array_length(discard_pile) > 0
  and (discard_pile -> (jsonb_array_length(discard_pile) - 1) ->> 'value') ~ '^[0-9]+$';

create or replace function public.play_game_cards(p_room_id uuid, p_card_uids text[])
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

  select * into gs
  from public.game_states
  where room_id=p_room_id
  for update;

  if not found or gs.status <> 'playing' then raise exception 'Partida não está ativa.'; end if;
  if gs.current_turn <> auth.uid() then raise exception 'Ainda não é sua vez.'; end if;

  select hand into h
  from public.player_hands
  where room_id=p_room_id and user_id=auth.uid()
  for update;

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

  -- A última carta selecionada (na ordem da mão) define o próximo objetivo.
  last_card := chosen->(jsonb_array_length(chosen)-1);

  select coalesce(jsonb_agg(value),'[]'::jsonb) into remaining
  from jsonb_array_elements(h)
  where not (value->>'uid'=any(p_card_uids));

  update public.player_hands
  set hand=remaining
  where room_id=p_room_id and user_id=auth.uid();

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

  select seat into current_seat
  from public.room_players
  where room_id=p_room_id and user_id=auth.uid();

  select count(*) into player_count
  from public.room_players
  where room_id=p_room_id;

  target_seat := (current_seat % player_count) + 1;

  select user_id into target
  from public.room_players
  where room_id=p_room_id and seat=target_seat;

  update public.game_states
  set current_turn=target,updated_at=now()
  where room_id=p_room_id;
end;
$$;

grant execute on function public.play_game_cards(uuid,text[]) to authenticated;
