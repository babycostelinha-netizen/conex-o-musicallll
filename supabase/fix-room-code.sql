-- Correção para projetos Supabase em que pgcrypto não está no search_path.
-- Execute este SQL no Supabase SQL Editor.

create or replace function public.create_game_room(p_max_players integer default 4)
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
  if p_max_players < 2 or p_max_players > 4 then raise exception 'A sala aceita de 2 a 4 jogadores.'; end if;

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

grant execute on function public.create_game_room(integer) to authenticated;
