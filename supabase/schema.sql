-- Conexão Musical: autenticação social e salas online (MVP)
-- Cole este arquivo inteiro no Supabase SQL Editor e clique em Run.

create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null unique,
  display_name text not null default 'Jogador',
  created_at timestamptz not null default now()
);

create table if not exists public.friend_requests (
  id uuid primary key default gen_random_uuid(),
  sender_id uuid not null references public.profiles(id) on delete cascade,
  receiver_id uuid not null references public.profiles(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending','accepted','rejected')),
  created_at timestamptz not null default now(),
  unique (sender_id, receiver_id),
  check (sender_id <> receiver_id)
);

create table if not exists public.rooms (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  host_id uuid not null references public.profiles(id) on delete cascade,
  status text not null default 'waiting' check (status in ('waiting','playing','finished')),
  max_players integer not null default 4 check (max_players between 2 and 4),
  created_at timestamptz not null default now()
);

create table if not exists public.room_players (
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  seat integer not null check (seat between 1 and 4),
  joined_at timestamptz not null default now(),
  primary key (room_id, user_id),
  unique (room_id, seat)
);

create index if not exists friend_requests_receiver_idx on public.friend_requests(receiver_id, status);
create index if not exists rooms_status_idx on public.rooms(status);
create index if not exists room_players_user_idx on public.room_players(user_id);

-- Cria automaticamente o perfil quando alguém se cadastra.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  wanted_username text;
begin
  wanted_username := lower(coalesce(
    nullif(new.raw_user_meta_data ->> 'username', ''),
    'jogador_' || substr(replace(new.id::text, '-', ''), 1, 8)
  ));
  insert into public.profiles (id, username, display_name)
  values (
    new.id,
    wanted_username,
    coalesce(nullif(new.raw_user_meta_data ->> 'display_name', ''), wanted_username)
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created_profile on auth.users;
create trigger on_auth_user_created_profile
after insert on auth.users
for each row execute procedure public.handle_new_user();

alter table public.profiles enable row level security;
alter table public.friend_requests enable row level security;
alter table public.rooms enable row level security;
alter table public.room_players enable row level security;

drop policy if exists "Profiles visible to signed-in users" on public.profiles;
create policy "Profiles visible to signed-in users"
on public.profiles for select to authenticated using (true);

drop policy if exists "Users update own profile" on public.profiles;
create policy "Users update own profile"
on public.profiles for update to authenticated
using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "Users see their friend requests" on public.friend_requests;
create policy "Users see their friend requests"
on public.friend_requests for select to authenticated
using (sender_id = auth.uid() or receiver_id = auth.uid());

drop policy if exists "Users send friend requests" on public.friend_requests;
create policy "Users send friend requests"
on public.friend_requests for insert to authenticated
with check (sender_id = auth.uid() and receiver_id <> auth.uid());

drop policy if exists "Receivers answer friend requests" on public.friend_requests;
create policy "Receivers answer friend requests"
on public.friend_requests for update to authenticated
using (receiver_id = auth.uid() and status = 'pending')
with check (receiver_id = auth.uid() and status in ('accepted','rejected'));

drop policy if exists "Room members see their rooms" on public.rooms;
create policy "Room members see their rooms"
on public.rooms for select to authenticated
using (
  host_id = auth.uid()
  or exists (
    select 1 from public.room_players rp
    where rp.room_id = rooms.id and rp.user_id = auth.uid()
  )
);

drop policy if exists "Users create rooms as host" on public.rooms;
create policy "Users create rooms as host"
on public.rooms for insert to authenticated
with check (host_id = auth.uid());

drop policy if exists "Hosts update their rooms" on public.rooms;
create policy "Hosts update their rooms"
on public.rooms for update to authenticated
using (host_id = auth.uid()) with check (host_id = auth.uid());

drop policy if exists "Room members see members" on public.room_players;
create policy "Room members see members"
on public.room_players for select to authenticated
using (
  exists (
    select 1 from public.room_players mine
    where mine.room_id = room_players.room_id and mine.user_id = auth.uid()
  )
  or exists (
    select 1 from public.rooms r
    where r.id = room_players.room_id and r.host_id = auth.uid()
  )
);

-- Criação de sala e entrada por código acontecem no banco, evitando disputa de vagas.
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
    new_code := upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 6));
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

create or replace function public.join_game_room(p_code text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  target_room public.rooms%rowtype;
  next_seat integer;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro.'; end if;

  select * into target_room
  from public.rooms
  where code = upper(trim(p_code)) and status = 'waiting'
  for update;

  if not found then raise exception 'Sala não encontrada ou partida já iniciada.'; end if;

  if exists (
    select 1 from public.room_players
    where room_id = target_room.id and user_id = auth.uid()
  ) then
    return target_room.id;
  end if;

  select coalesce(max(seat), 0) + 1 into next_seat
  from public.room_players where room_id = target_room.id;

  if next_seat > target_room.max_players then raise exception 'Essa sala está cheia.'; end if;

  insert into public.room_players(room_id, user_id, seat)
  values(target_room.id, auth.uid(), next_seat);

  return target_room.id;
end;
$$;

grant execute on function public.create_game_room(integer) to authenticated;
grant execute on function public.join_game_room(text) to authenticated;

-- Habilita eventos em tempo real para a sala e a lista de participantes.
do $$
begin
  alter publication supabase_realtime add table public.rooms;
exception when duplicate_object then null;
end $$;
do $$
begin
  alter publication supabase_realtime add table public.room_players;
exception when duplicate_object then null;
end $$;
