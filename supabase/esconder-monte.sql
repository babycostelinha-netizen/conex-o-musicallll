-- Conexão Musical: ninguém lê as próximas cartas do monte pelo navegador.
-- Execute depois de matchmaking.sql e com o index.html novo já publicado.
-- As funções do jogo continuam lendo o monte; os jogadores só recebem a quantidade.
alter table public.game_states add column if not exists draw_count integer
  generated always as (jsonb_array_length(draw_pile)) stored;
revoke select on public.game_states from anon, authenticated;
grant select (room_id,discard_pile,current_turn,direction,status,updated_at,target_value,draw_count)
  on public.game_states to authenticated;
notify pgrst, 'reload schema';

-- Funções das regras antigas, sem uso no jogo atual: uma delas aceitava figura sem fechar a soma.
revoke execute on function public.play_game_card(uuid,text), public.pass_game_turn(uuid) from public, anon, authenticated;
