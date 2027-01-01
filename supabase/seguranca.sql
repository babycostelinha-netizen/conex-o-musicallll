-- Conexão Musical: fecha o que a página não usa e limita abusos.
-- Execute depois de ate-10-desafio-conquistas.sql. Pode ser executado de novo sem problema.

-- Quem não entrou na conta não lê nem escreve nada. Quem entrou só faz o que o jogo precisa.
revoke all on public.profiles, public.friend_requests, public.rooms, public.room_players,
  public.player_hands, public.game_states, public.matchmaking_queue from anon;
revoke insert, update, delete, truncate, references, trigger on public.profiles, public.friend_requests, public.rooms,
  public.room_players, public.player_hands, public.game_states from authenticated;
revoke all on public.matchmaking_queue from authenticated;
-- Pedido de amizade: só dá para pedir e responder; não dá para inventar uma amizade já aceita.
grant insert (sender_id, receiver_id), update (status) on public.friend_requests to authenticated;

-- Salas só nascem e mudam pelas funções do jogo.
drop policy if exists "Users create rooms as host" on public.rooms;
drop policy if exists "Hosts update their rooms" on public.rooms;
drop policy if exists "Users update own profile" on public.profiles;

revoke execute on function public.draw_game_card(uuid), public.play_game_cards(uuid,text[]), public.join_game_room(text), public.is_room_member(uuid) from public, anon;
grant execute on function public.draw_game_card(uuid), public.play_game_cards(uuid,text[]), public.join_game_room(text), public.is_room_member(uuid) to authenticated;
revoke execute on function public.handle_new_user() from public, anon, authenticated;

-- Limites contra robôs: 15 salas por hora e 30 pedidos de amizade por dia, por pessoa.
create or replace function public.limit_abuse()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_table_name='rooms' then
    if not new.matchmade and (select count(*) from public.rooms where host_id=new.host_id and not matchmade and created_at > now()-interval '1 hour') >= 15 then
      raise exception 'Você criou salas demais. Espere um pouco e tente de novo.';
    end if;
  elsif (select count(*) from public.friend_requests where sender_id=new.sender_id and created_at > now()-interval '1 day') >= 30 then
    raise exception 'Você já mandou muitos pedidos hoje. Tente amanhã.';
  end if;
  return new;
end $$;
revoke execute on function public.limit_abuse() from public, anon, authenticated;
drop trigger if exists rooms_limit_abuse on public.rooms;
create trigger rooms_limit_abuse before insert on public.rooms for each row execute function public.limit_abuse();
drop trigger if exists friend_requests_limit_abuse on public.friend_requests;
create trigger friend_requests_limit_abuse before insert on public.friend_requests for each row execute function public.limit_abuse();

-- Nome e usuário respeitam o tamanho da tela de cadastro mesmo se alguém pular a página.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  wanted_username text := left(lower(regexp_replace(coalesce(new.raw_user_meta_data ->> 'username',''), '[[:cntrl:]]', '', 'g')), 20);
  wanted_name text := left(btrim(regexp_replace(coalesce(new.raw_user_meta_data ->> 'display_name',''), '[[:cntrl:]]', '', 'g')), 24);
begin
  wanted_username := coalesce(nullif(wanted_username,''), 'jogador_' || substr(replace(new.id::text, '-', ''), 1, 8));
  insert into public.profiles (id, username, display_name)
  values (new.id, wanted_username, coalesce(nullif(wanted_name,''), wanted_username))
  on conflict (id) do nothing;
  return new;
end $$;
notify pgrst, 'reload schema';
