-- Matchmaking start must not publish status=playing before the first complete
-- authoritative snapshot is committed. Clients can miss a Realtime event, so
-- status and game_state must become playable in the same transaction.

-- Repair rooms stranded by the previous two-step start. Moving them back to
-- waiting causes the host's existing starting-state listener to retry safely.
update public.game_rooms
set status = 'waiting',
    started_at = null,
    matchmaking_updated_at = timezone('utc', now())
where room_kind = 'matchmaking'
  and status = 'playing'
  and matchmaking_state = 'starting'
  and (
    game_state is null
    or jsonb_typeof(game_state -> 'players') <> 'array'
    or jsonb_array_length(game_state -> 'players') <> max_players
  );

create or replace function public.start_matchmaking_room(p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_room public.game_rooms%rowtype;
  v_count integer;
begin
  select *
  into v_room
  from public.game_rooms
  where id = p_room_id
  for update;

  if not found or v_room.room_kind <> 'matchmaking' then
    raise exception 'MATCHMAKING_ROOM_INVALID';
  end if;
  if v_room.host_id <> auth.uid() then
    raise exception 'NOT_HOST';
  end if;
  if v_room.status = 'playing'
    and jsonb_typeof(v_room.game_state -> 'players') = 'array'
    and jsonb_array_length(v_room.game_state -> 'players') = v_room.max_players
  then
    return;
  end if;
  if v_room.status not in ('waiting', 'playing')
    or v_room.matchmaking_state <> 'starting' then
    raise exception 'MATCHMAKING_ALREADY_STARTING';
  end if;

  select public.matchmaking_active_human_count(p_room_id)
  into v_count;
  if v_count not in (2, 3, 4)
    or v_count + v_room.bots_to_fill <> v_room.max_players
    or (v_count = v_room.max_players and v_room.bots_to_fill <> 0) then
    raise exception 'MATCHMAKING_ROOM_INVALID';
  end if;

  -- Heal a start left half-published by the previous implementation.
  -- apply_game_action(startGame) performs the atomic playing + state commit.
  update public.game_rooms
  set status = 'waiting',
      started_at = null,
      matchmaking_updated_at = timezone('utc', now())
  where id = p_room_id;
end;
$function$;

revoke all on function public.start_matchmaking_room(uuid) from public;
grant execute on function public.start_matchmaking_room(uuid) to authenticated;
