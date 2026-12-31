-- Intentional-exit policy:
--   * a four-human table is cancelled as soon as all four players leave;
--   * a bot-filled table is cancelled one minute after its last human leaves;
--   * crashes/background disconnects keep the normal five-minute reclaim window.

create or replace function public.leave_active_game(
  p_room_id uuid,
  p_device_id text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_room public.game_rooms%rowtype;
  v_total_humans integer := 0;
  v_voluntary_leavers integer := 0;
  v_last_voluntary_leave timestamptz;
  v_now timestamptz := timezone('utc', now());
begin
  if v_uid is null or nullif(trim(p_device_id), '') is null then
    raise exception 'NOT_AUTHENTICATED';
  end if;

  select * into v_room
  from public.game_rooms
  where id = p_room_id
  for update;

  if not found or v_room.status <> 'playing' then
    return jsonb_build_object('terminated', true, 'active_humans', 0);
  end if;

  update public.room_players
  set is_online = false,
      last_seen = v_now,
      voluntary_left_at = v_now
  where room_id = p_room_id
    and player_id = v_uid
    and (active_device_id = p_device_id or active_device_id is null);

  if not found then
    raise exception 'ACTIVE_ON_ANOTHER_DEVICE';
  end if;

  select count(*)::integer,
         count(*) filter (where voluntary_left_at is not null)::integer,
         max(voluntary_left_at)
  into v_total_humans, v_voluntary_leavers, v_last_voluntary_leave
  from public.room_players
  where room_id = p_room_id;

  -- A complete human table has no reason to keep server state alive once every
  -- player explicitly exits. Bot-filled games get a short undo/rejoin window.
  if v_total_humans >= 4 and v_voluntary_leavers = v_total_humans then
    update public.game_rooms
    set status = 'cancelled',
        matchmaking_state = 'none',
        bots_to_fill = 0,
        bot_yes_votes = 0,
        state_updated_at = v_now
    where id = p_room_id;

    update public.profiles p
    set online_ban_until = null,
        updated_at = v_now
    where p.id in (
      select rp.player_id
      from public.room_players rp
      where rp.room_id = p_room_id
    );

    return jsonb_build_object(
      'terminated', true,
      'active_humans', 0,
      'voluntary_leavers', v_voluntary_leavers
    );
  end if;

  return jsonb_build_object(
    'terminated', false,
    'active_humans', v_total_humans - v_voluntary_leavers,
    'voluntary_leavers', v_voluntary_leavers,
    'empty_since', case
      when v_total_humans > 0 and v_voluntary_leavers = v_total_humans
        then v_last_voluntary_leave
      else null
    end,
    'terminates_at', case
      when v_total_humans > 0 and v_voluntary_leavers = v_total_humans
        then v_last_voluntary_leave + interval '1 minute'
      else null
    end
  );
end;
$$;

revoke all on function public.leave_active_game(uuid, text) from public;
grant execute on function public.leave_active_game(uuid, text) to authenticated;

create or replace function public.process_room_absences(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room public.game_rooms%rowtype;
  v_player record;
  v_next_state jsonb;
  v_detached int := 0;
  v_bot_takeovers int := 0;
  v_active_humans int := 0;
  v_total_humans int := 0;
  v_voluntary_leavers int := 0;
  v_last_voluntary_leave timestamptz;
  v_now timestamptz := timezone('utc', now());
  v_reclaim_window interval := interval '5 minutes';
  v_empty_bot_room_grace interval := interval '1 minute';
  v_bot_delay interval := interval '30 seconds';
  v_max_match_age interval := interval '6 hours';
begin
  select * into v_room
  from public.game_rooms
  where id = p_room_id
  for update;

  if not found or v_room.status not in ('waiting', 'playing') then
    return jsonb_build_object('processed', false, 'bot_takeovers', 0);
  end if;

  if v_room.status = 'playing'
    and coalesce(v_room.started_at, v_room.created_at) < v_now - v_max_match_age then
    select count(*)::int into v_detached
    from public.room_players
    where room_id = p_room_id;

    update public.game_rooms
    set status = 'cancelled',
        matchmaking_state = 'none',
        bots_to_fill = 0,
        bot_yes_votes = 0,
        state_updated_at = v_now
    where id = p_room_id;

    return jsonb_build_object(
      'detached', v_detached,
      'bot_takeovers', 0,
      'terminated', true,
      'expired', true,
      'active_humans', 0
    );
  end if;

  if v_room.status = 'playing' then
    select count(*)::int,
           count(*) filter (where voluntary_left_at is not null)::int,
           max(voluntary_left_at)
    into v_total_humans, v_voluntary_leavers, v_last_voluntary_leave
    from public.room_players
    where room_id = p_room_id;

    if v_total_humans > 0
      and v_voluntary_leavers = v_total_humans
      and (
        v_total_humans >= 4
        or v_last_voluntary_leave <= v_now - v_empty_bot_room_grace
      ) then
      update public.game_rooms
      set status = 'cancelled',
          matchmaking_state = 'none',
          bots_to_fill = 0,
          bot_yes_votes = 0,
          state_updated_at = v_now
      where id = p_room_id;

      update public.profiles p
      set online_ban_until = null,
          updated_at = v_now
      where p.id in (
        select rp.player_id
        from public.room_players rp
        where rp.room_id = p_room_id
      );

      return jsonb_build_object(
        'detached', 0,
        'bot_takeovers', 0,
        'terminated', true,
        'expired', false,
        'empty_room', true,
        'active_humans', 0
      );
    end if;
  end if;

  if v_room.status = 'playing' and v_room.game_state is not null then
    for v_player in
      select rp.player_id
      from public.room_players rp
      where rp.room_id = p_room_id
        and rp.last_seen <= v_now - v_bot_delay
    loop
      v_next_state := public.mark_player_bot_in_game_state(
        v_room.game_state,
        v_player.player_id::text,
        v_room.game_type
      );

      if v_next_state is distinct from v_room.game_state then
        update public.game_rooms
        set game_state = v_next_state,
            state_updated_at = v_now
        where id = p_room_id;
        v_room.game_state := v_next_state;
        v_bot_takeovers := v_bot_takeovers + 1;
      end if;
    end loop;
  end if;

  for v_player in
    select rp.player_id
    from public.room_players rp
    where rp.room_id = p_room_id
      and rp.last_seen < v_now - v_reclaim_window
  loop
    delete from public.room_players
    where room_id = p_room_id
      and player_id = v_player.player_id;
    v_detached := v_detached + 1;
  end loop;

  select count(*)::int into v_active_humans
  from public.room_players rp
  where rp.room_id = p_room_id
    and rp.last_seen >= v_now - v_reclaim_window;

  if v_active_humans = 0 then
    update public.game_rooms
    set status = 'cancelled',
        matchmaking_state = 'none',
        bots_to_fill = 0,
        bot_yes_votes = 0,
        state_updated_at = v_now
    where id = p_room_id and status in ('waiting', 'playing');

    return jsonb_build_object(
      'detached', v_detached,
      'bot_takeovers', v_bot_takeovers,
      'terminated', true,
      'expired', false,
      'active_humans', 0
    );
  end if;

  return jsonb_build_object(
    'detached', v_detached,
    'bot_takeovers', v_bot_takeovers,
    'terminated', false,
    'expired', false,
    'active_humans', v_active_humans,
    'empty_room', v_total_humans > 0
      and v_voluntary_leavers = v_total_humans,
    'terminates_at', case
      when v_total_humans > 0 and v_voluntary_leavers = v_total_humans
        then v_last_voluntary_leave + v_empty_bot_room_grace
      else null
    end
  );
end;
$$;

revoke all on function public.process_room_absences(uuid) from public;
grant execute on function public.process_room_absences(uuid) to authenticated;

create or replace function public.get_online_play_status(p_device_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_membership record;
  v_ban timestamptz;
  v_room_id uuid;
  v_room_status text;
  v_last_seen timestamptz;
  v_is_online boolean;
  v_active_device_id text;
  v_voluntary_left_at timestamptz;
  v_total_humans int := 0;
  v_voluntary_leavers int := 0;
  v_last_voluntary_leave timestamptz;
  v_reclaim_window interval := interval '5 minutes';
  v_empty_bot_room_grace interval := interval '1 minute';
  v_grace_ends timestamptz;
  v_can_join boolean := true;
  v_has_membership boolean := false;
  v_active_elsewhere boolean := false;
  v_recovery_available boolean := false;
  v_empty_room_pending boolean := false;
begin
  if v_uid is null then
    return jsonb_build_object('can_join_new_online', false);
  end if;

  update public.profiles
  set online_ban_until = null,
      updated_at = timezone('utc', now())
  where id = v_uid
    and online_ban_until is not null
    and online_ban_until <= timezone('utc', now());

  for v_membership in
    select gr.id
    from public.room_players rp
    join public.game_rooms gr on gr.id = rp.room_id
    where rp.player_id = v_uid and gr.status in ('waiting', 'playing')
  loop
    perform public.process_room_absences(v_membership.id);
  end loop;

  select online_ban_until into v_ban
  from public.profiles where id = v_uid;

  select gr.id, gr.status, rp.last_seen, rp.is_online,
         rp.active_device_id, rp.voluntary_left_at
  into v_room_id, v_room_status, v_last_seen, v_is_online,
       v_active_device_id, v_voluntary_left_at
  from public.room_players rp
  join public.game_rooms gr on gr.id = rp.room_id
  where rp.player_id = v_uid and gr.status in ('waiting', 'playing')
  order by rp.joined_at desc
  limit 1;

  if found then
    v_has_membership := true;
    v_can_join := false;
    v_active_elsewhere := v_is_online
      and v_active_device_id is not null
      and v_active_device_id is distinct from p_device_id;
    v_recovery_available := not v_active_elsewhere;

    if v_voluntary_left_at is not null and v_room_status = 'playing' then
      select count(*)::int,
             count(*) filter (where voluntary_left_at is not null)::int,
             max(voluntary_left_at)
      into v_total_humans, v_voluntary_leavers, v_last_voluntary_leave
      from public.room_players
      where room_id = v_room_id;

      v_empty_room_pending := v_total_humans > 0
        and v_total_humans < 4
        and v_voluntary_leavers = v_total_humans;
    end if;

    if v_empty_room_pending then
      v_grace_ends := v_last_voluntary_leave + v_empty_bot_room_grace;
    elsif not v_is_online then
      v_grace_ends := v_last_seen + v_reclaim_window;
    end if;
  elsif v_ban is not null then
    update public.profiles
    set online_ban_until = null,
        updated_at = timezone('utc', now())
    where id = v_uid;
    v_ban := null;
  end if;

  if v_ban is not null and v_ban > timezone('utc', now()) then
    v_can_join := false;
  end if;

  return jsonb_build_object(
    'can_join_new_online', v_can_join,
    'has_active_membership', v_has_membership,
    'active_on_another_device', v_active_elsewhere,
    'recovery_available', v_recovery_available,
    'empty_room_termination_pending', v_empty_room_pending,
    'online_ban_until', v_ban,
    'grace_ends_at', case
      when v_has_membership and not v_active_elsewhere then v_grace_ends
      else null
    end,
    'room_id', case when v_has_membership then v_room_id else null end,
    'room_status', case when v_has_membership then v_room_status else null end
  );
end;
$$;

revoke all on function public.get_online_play_status(text) from public;
grant execute on function public.get_online_play_status(text) to authenticated;
