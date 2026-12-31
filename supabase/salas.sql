create or replace function public.close_room(p_room_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r public.rooms%rowtype;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;
  select * into r from public.rooms where id=p_room_id for update;
  if not found then return; end if;
  if not exists(select 1 from public.room_players where room_id=p_room_id and user_id=auth.uid()) and r.host_id<>auth.uid() then
    raise exception 'Você não está nessa sala.';
  end if;
  -- O anfitrião, ou quem sai no meio da partida, encerra a sala para todos.
  if r.host_id=auth.uid() or r.status='playing' then
    delete from public.rooms where id=p_room_id;
    return;
  end if;
  delete from public.room_players where room_id=p_room_id and user_id=auth.uid();
  delete from public.player_hands where room_id=p_room_id and user_id=auth.uid();
  if r.status='waiting' then
    update public.room_players rp set seat=x.n
    from (select user_id,row_number() over (order by seat)::int n from public.room_players where room_id=p_room_id) x
    where rp.room_id=p_room_id and rp.user_id=x.user_id and rp.seat<>x.n;
  end if;
end $$;

create or replace function public.game_hand_counts(p_room_id uuid)
returns table(user_id uuid, cards integer) language sql stable security definer set search_path = public as $$
  select h.user_id, jsonb_array_length(h.hand) from public.player_hands h
  where h.room_id=p_room_id and public.is_room_member(p_room_id);
$$;

revoke execute on function public.close_room(uuid), public.game_hand_counts(uuid) from public, anon;
grant execute on function public.close_room(uuid), public.game_hand_counts(uuid) to authenticated;
