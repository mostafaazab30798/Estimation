-- Part 2: Complete remaining RLS InitPlan policy updates and revoke unnecessary anon/client RPC EXECUTE grants.

alter policy "Only host can delete their room" on public.game_rooms
  to authenticated using ((select auth.uid()) = host_id);

alter policy "Users can delete their own game history" on public.game_history
  to authenticated using ((select auth.uid()) = user_id);

alter policy "Owners delete own private hand" on public.player_private_hands
  to authenticated using ((select auth.uid()) = player_id);

do $$
declare
  v_fn record;
begin
  if exists (select 1 from pg_namespace where nspname = 'tests') then
    execute 'revoke all on schema tests from public, anon, authenticated';
    for v_fn in
      select p.proname, pg_get_function_identity_arguments(p.oid) as args
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'tests'
    loop
      execute format(
        'revoke all on function tests.%I(%s) from public, anon, authenticated',
        v_fn.proname,
        v_fn.args
      );
      execute format(
        'alter function tests.%I(%s) set search_path = public, auth',
        v_fn.proname,
        v_fn.args
      );
    end loop;
  end if;

  for v_fn in
    select p.proname, pg_get_function_identity_arguments(p.oid) as args
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef = true
  loop
    execute format(
      'revoke all on function public.%I(%s) from public, anon',
      v_fn.proname,
      v_fn.args
    );
  end loop;
end;
$$;

revoke all on function public.apply_game_action(uuid, uuid, text, jsonb, uuid, bigint, jsonb, jsonb)
  from public, anon, authenticated;
grant execute on function public.apply_game_action(uuid, uuid, text, jsonb, uuid, bigint, jsonb, jsonb)
  to service_role;

revoke all on function public.award_authority_match_xp(uuid, text, jsonb)
  from public, anon, authenticated;
grant execute on function public.award_authority_match_xp(uuid, text, jsonb)
  to service_role;

revoke all on function public.get_authority_room_state(uuid)
  from public, anon, authenticated;
grant execute on function public.get_authority_room_state(uuid)
  to service_role;

revoke all on function public.load_authority_roster_players(uuid)
  from public, anon, authenticated;
grant execute on function public.load_authority_roster_players(uuid)
  to service_role;

revoke all on function public.check_action_rate_limit(uuid, uuid, integer, integer)
  from public, anon, authenticated;
grant execute on function public.check_action_rate_limit(uuid, uuid, integer, integer)
  to service_role;

revoke all on function public.get_room_private_hands_for_host(uuid)
  from public, anon, authenticated;
grant execute on function public.get_room_private_hands_for_host(uuid)
  to service_role;

revoke all on function public.save_game_state(uuid, jsonb)
  from public, anon, authenticated;
grant execute on function public.save_game_state(uuid, jsonb)
  to service_role;

revoke all on function public.save_player_hand(uuid, uuid, jsonb)
  from public, anon, authenticated;
grant execute on function public.save_player_hand(uuid, uuid, jsonb)
  to service_role;

revoke all on function public.sweep_stale_rooms()
  from public, anon, authenticated;
grant execute on function public.sweep_stale_rooms()
  to service_role;

revoke all on function public.handle_new_user()
  from public, anon, authenticated;
grant execute on function public.handle_new_user()
  to service_role;

revoke all on function public.prevent_multiple_active_room_memberships()
  from public, anon, authenticated;
grant execute on function public.prevent_multiple_active_room_memberships()
  to service_role;

revoke all on function public.sync_leaderboard_entry()
  from public, anon, authenticated;
grant execute on function public.sync_leaderboard_entry()
  to service_role;
