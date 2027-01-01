-- Conexão Musical: placar de vitórias e revanche. Execute depois de matchmaking.sql e esconder-monte.sql.
-- Pode ser executado de novo sem problema.

alter table public.game_states add column if not exists game_id uuid not null default gen_random_uuid();
alter table public.room_players add column if not exists rematch boolean not null default false;

-- Uma linha por jogador em cada partida online terminada. Só as funções do jogo escrevem aqui.
create table if not exists public.game_results (
  game_id uuid not null,
  user_id uuid not null references public.profiles(id) on delete cascade,
  room_id uuid not null,
  won boolean not null,
  played_at timestamptz not null default now(),
  primary key (game_id, user_id)
);
create index if not exists game_results_user on public.game_results(user_id);
create index if not exists game_results_room on public.game_results(room_id);
alter table public.game_results enable row level security;
revoke all on public.game_results from anon, authenticated;

create or replace function public.record_game_result()
returns trigger language plpgsql security definer set search_path = public as $$
declare winner uuid;
begin
  if new.status<>'finished' or old.status='finished' then return null; end if;
  select user_id into winner from public.player_hands where room_id=new.room_id and jsonb_array_length(hand)=0 limit 1;
  if winner is null then
    -- Acabou porque os outros saíram: vence quem ficou, se a partida chegou a valer (ver remove_match_player).
    if not exists(select 1 from public.game_results where game_id=new.game_id) then return null; end if;
    select user_id into winner from public.room_players rp where room_id=new.room_id
      and not exists(select 1 from public.game_results r where r.game_id=new.game_id and r.user_id=rp.user_id) limit 1;
  end if;
  insert into public.game_results(game_id,user_id,room_id,won)
  select new.game_id, rp.user_id, new.room_id, rp.user_id=winner from public.room_players rp where rp.room_id=new.room_id
  on conflict do nothing;
  return null;
end $$;
drop trigger if exists game_states_record_result on public.game_states;
create trigger game_states_record_result after update on public.game_states
for each row execute function public.record_game_result();

-- Igual a matchmaking.sql, mas quem abandona uma partida já começada leva a derrota.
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
    if jsonb_array_length(gs.discard_pile)>1 then
      insert into public.game_results(game_id,user_id,room_id,won) values(gs.game_id,p_user_id,p_room_id,false) on conflict do nothing;
    end if;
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

-- Cada um pede; quando todos que ficaram na mesa aceitam, a nova partida começa na mesma sala.
create or replace function public.rematch(p_room_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare gs public.game_states%rowtype; owner uuid; first_player uuid;
begin
  if not public.is_room_member(p_room_id) then raise exception 'Você não está nessa sala.'; end if;
  select * into gs from public.game_states where room_id=p_room_id for update;
  if not found or gs.status<>'finished' then return; end if;
  if (select count(*) from public.room_players where room_id=p_room_id)<2 then raise exception 'Os outros jogadores já saíram.'; end if;
  update public.room_players set rematch=true where room_id=p_room_id and user_id=auth.uid();
  if exists(select 1 from public.room_players where room_id=p_room_id and not rematch) then return; end if;
  -- Quem perdeu começa.
  select rp.user_id into first_player from public.room_players rp join public.player_hands h using(room_id,user_id)
  where rp.room_id=p_room_id and jsonb_array_length(h.hand)>0 order by rp.seat limit 1;
  select host_id into owner from public.rooms where id=p_room_id for update;
  delete from public.game_states where room_id=p_room_id;
  delete from public.player_hands where room_id=p_room_id;
  update public.room_players set rematch=false, idle_strikes=0 where room_id=p_room_id;
  update public.rooms set host_id=auth.uid() where id=p_room_id; -- start_game só aceita o dono da sala
  perform public.start_game(p_room_id);
  update public.rooms set host_id=owner where id=p_room_id;
  if first_player is not null then update public.game_states set current_turn=first_player where room_id=p_room_id; end if;
end $$;

create or replace function public.room_score(p_room_id uuid)
returns table(user_id uuid, wins integer) language sql stable security definer set search_path = public as $$
  select rp.user_id, (select count(*) from public.game_results r where r.room_id=p_room_id and r.user_id=rp.user_id and r.won)::int
  from public.room_players rp where rp.room_id=p_room_id and public.is_room_member(p_room_id) order by rp.seat;
$$;

-- Os 30 primeiros, mais a linha de quem pergunta.
create or replace function public.scoreboard()
returns table(place integer, user_id uuid, display_name text, wins integer, games integer)
language sql stable security definer set search_path = public as $$
  with t as (
    select r.user_id, count(*) filter (where r.won)::int w, count(*)::int g from public.game_results r group by 1
  ), o as (select t.*, (rank() over (order by w desc, g))::int pos from t)
  select o.pos, o.user_id, p.display_name, o.w, o.g from o join public.profiles p on p.id=o.user_id
  where auth.uid() is not null and (o.pos<=30 or o.user_id=auth.uid()) order by o.pos, p.display_name;
$$;

-- Partidas que já tinham terminado antes do placar existir.
insert into public.game_results(game_id,user_id,room_id,won,played_at)
select g.game_id,h.user_id,g.room_id,jsonb_array_length(h.hand)=0,g.updated_at
from public.game_states g join public.player_hands h on h.room_id=g.room_id
where g.status='finished' and exists(select 1 from public.player_hands x where x.room_id=g.room_id and jsonb_array_length(x.hand)=0)
on conflict do nothing;

revoke execute on function public.record_game_result(), public.remove_match_player(uuid,uuid) from public, anon, authenticated;
revoke execute on function public.rematch(uuid), public.room_score(uuid), public.scoreboard() from public, anon;
grant execute on function public.rematch(uuid), public.room_score(uuid), public.scoreboard() to authenticated;
notify pgrst, 'reload schema';
