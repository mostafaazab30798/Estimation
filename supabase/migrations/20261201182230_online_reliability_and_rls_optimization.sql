-- Part 1: Additive & In-Place Online Reliability, Indexes, Views & RLS InitPlan Optimization

create table if not exists public.leaderboard_entries (
  id uuid primary key references public.profiles(id) on delete cascade,
  username text,
  avatar_url text,
  xp bigint not null default 0,
  level integer not null default 1,
  games_played integer not null default 0,
  games_won integer not null default 0,
  created_at timestamptz not null default timezone('utc', now()),
  updated_at timestamptz not null default timezone('utc', now()),
  is_listed boolean not null default true
);

create index if not exists idx_leaderboard_entries_xp_desc
  on public.leaderboard_entries (xp desc)
  where is_listed = true;

alter table public.leaderboard_entries enable row level security;

grant select on table public.leaderboard_entries to anon, authenticated, service_role;
grant all on table public.leaderboard_entries to service_role;

do $$
begin
  if not exists (
    select 1 from pg_policies
    where schemaname = 'public'
      and tablename = 'leaderboard_entries'
      and policyname = 'Anyone can view listed leaderboard entries'
  ) then
    create policy "Anyone can view listed leaderboard entries"
      on public.leaderboard_entries
      for select
      to anon, authenticated
      using (is_listed = true);
  end if;
end;
$$;

create or replace function public.sync_leaderboard_entry()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_is_registered boolean := false;
begin
  select (
    coalesce(u.is_anonymous, false) = false
    and u.email is not null
    and trim(both from u.email) <> ''
  )
  into v_is_registered
  from auth.users u
  where u.id = new.id;

  insert into public.leaderboard_entries (
    id, username, avatar_url, xp, level, games_played, games_won, created_at, updated_at, is_listed
  )
  values (
    new.id,
    new.username,
    new.avatar_url,
    coalesce(new.xp, 0),
    coalesce(new.level, 1),
    coalesce(new.games_played, 0),
    coalesce(new.games_won, 0),
    coalesce(new.created_at, timezone('utc', now())),
    coalesce(new.updated_at, timezone('utc', now())),
    coalesce(v_is_registered, false)
  )
  on conflict (id) do update set
    username = excluded.username,
    avatar_url = excluded.avatar_url,
    xp = excluded.xp,
    level = excluded.level,
    games_played = excluded.games_played,
    games_won = excluded.games_won,
    updated_at = excluded.updated_at,
    is_listed = excluded.is_listed;

  return new;
end;
$$;

do $$
begin
  if not exists (
    select 1 from pg_trigger
    where tgname = 'trg_sync_leaderboard_entry'
      and tgrelid = 'public.profiles'::regclass
  ) then
    create trigger trg_sync_leaderboard_entry
      after insert or update on public.profiles
      for each row execute function public.sync_leaderboard_entry();
  end if;
end;
$$;

insert into public.leaderboard_entries (
  id, username, avatar_url, xp, level, games_played, games_won, created_at, updated_at, is_listed
)
select
  p.id,
  p.username,
  p.avatar_url,
  coalesce(p.xp, 0),
  coalesce(p.level, 1),
  coalesce(p.games_played, 0),
  coalesce(p.games_won, 0),
  coalesce(p.created_at, timezone('utc', now())),
  coalesce(p.updated_at, timezone('utc', now())),
  (
    coalesce(u.is_anonymous, false) = false
    and u.email is not null
    and trim(both from u.email) <> ''
  )
from public.profiles p
join auth.users u on u.id = p.id
on conflict (id) do update set
  username = excluded.username,
  avatar_url = excluded.avatar_url,
  xp = excluded.xp,
  level = excluded.level,
  games_played = excluded.games_played,
  games_won = excluded.games_won,
  updated_at = excluded.updated_at,
  is_listed = excluded.is_listed;

create or replace view public.public_profiles
with (security_invoker = true)
as
select
  id,
  username,
  avatar_url,
  xp,
  level,
  games_played,
  games_won,
  created_at,
  updated_at
from public.leaderboard_entries
where is_listed = true;

grant select on public.public_profiles to anon, authenticated;

do $$
begin
  if not exists (
    select 1 from pg_policies
    where schemaname = 'public'
      and tablename = 'game_room_authority_secrets'
      and policyname = 'Service role manages authority secrets'
  ) then
    create policy "Service role manages authority secrets"
      on public.game_room_authority_secrets
      for all
      to service_role
      using (true)
      with check (true);
  end if;
end;
$$;

alter function public._estimation_placement_xp(integer) set search_path = public;
alter function public.validate_profile_username() set search_path = public;

create or replace function public.mark_player_bot_in_game_state(
  p_state jsonb,
  p_player_id text,
  p_game_type text
)
returns jsonb
language plpgsql
immutable
set search_path = public
as $$
declare
  v_players jsonb;
  v_idx int;
  v_player jsonb;
begin
  if p_state is null or p_player_id is null or p_player_id = '' then
    return p_state;
  end if;

  v_players := coalesce(p_state->'players', '[]'::jsonb);
  if jsonb_typeof(v_players) <> 'array' then
    return p_state;
  end if;

  for v_idx in 0..jsonb_array_length(v_players) - 1 loop
    v_player := v_players->v_idx;
    if v_player->>'id' = p_player_id then
      if p_game_type in ('ninety_nine', '99', 'basra') then
        v_players := jsonb_set(v_players, array[v_idx::text, 'isBot'], 'true'::jsonb);
      else
        return p_state || jsonb_build_object(
          'botPlayerIds',
          case
            when coalesce(p_state->'botPlayerIds', '[]'::jsonb) @> to_jsonb(p_player_id)
              then coalesce(p_state->'botPlayerIds', '[]'::jsonb)
            else coalesce(p_state->'botPlayerIds', '[]'::jsonb) || to_jsonb(p_player_id)
          end
        );
      end if;
      exit;
    end if;
  end loop;

  return jsonb_set(p_state, '{players}', v_players);
end;
$$;

create index if not exists idx_game_action_log_player_id
  on public.game_action_log (player_id);
create index if not exists idx_game_rooms_host_id
  on public.game_rooms (host_id);
create index if not exists idx_matchmaking_bot_votes_player_id
  on public.matchmaking_bot_votes (player_id);
create index if not exists idx_player_private_hands_player_id
  on public.player_private_hands (player_id);
create index if not exists idx_user_blocks_blocked_id
  on public.user_blocks (blocked_id);
create index if not exists idx_user_reports_reported_id
  on public.user_reports (reported_id);
create index if not exists idx_user_reports_reporter_id
  on public.user_reports (reporter_id);

alter policy "Users can view own profile." on public.profiles
  to authenticated using ((select auth.uid()) = id);
alter policy "Users can insert their own profile." on public.profiles
  to authenticated with check ((select auth.uid()) = id);
alter policy "Users can update their own profile." on public.profiles
  to authenticated using ((select auth.uid()) = id) with check ((select auth.uid()) = id);

alter policy "Authenticated users can create rooms" on public.game_rooms
  to authenticated with check ((select auth.uid()) = host_id);
alter policy "Only host can update their room" on public.game_rooms
  to authenticated using ((select auth.uid()) = host_id) with check ((select auth.uid()) = host_id);

alter policy "Authenticated users can join rooms" on public.room_players
  to authenticated with check ((select auth.uid()) = player_id);
alter policy "Users can update their own player record" on public.room_players
  to authenticated using ((select auth.uid()) = player_id) with check ((select auth.uid()) = player_id);
alter policy "Users can leave rooms" on public.room_players
  to authenticated using ((select auth.uid()) = player_id);

alter policy "Users can read own game history" on public.game_history
  to authenticated using ((select auth.uid()) = user_id);
alter policy "Users can insert their own game history" on public.game_history
  to authenticated with check ((select auth.uid()) = user_id);
alter policy "Users can update their own game history" on public.game_history
  to authenticated using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

alter policy "Room members can read matchmaking votes" on public.matchmaking_bot_votes
  to authenticated using (
    exists (
      select 1 from public.room_players rp
      where rp.room_id = matchmaking_bot_votes.room_id
        and rp.player_id = (select auth.uid())
    )
  );

alter policy "Owners read own private hand" on public.player_private_hands
  to authenticated using ((select auth.uid()) = player_id);
alter policy "Users read own match xp awards" on public.match_xp_awards
  to authenticated using ((select auth.uid()) = player_id);
alter policy "Users insert own reports" on public.user_reports
  to authenticated with check ((select auth.uid()) = reporter_id);
alter policy "Users view own reports" on public.user_reports
  to authenticated using ((select auth.uid()) = reporter_id);
alter policy "Users manage own blocks" on public.user_blocks
  to authenticated using ((select auth.uid()) = blocker_id) with check ((select auth.uid()) = blocker_id);

create or replace function public.promote_new_host(p_room_id uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room public.game_rooms%rowtype;
  v_new_host_id uuid;
  v_next_state jsonb;
  v_now timestamptz := timezone('utc', now());
  v_grace interval := interval '35 seconds';
begin
  if coalesce(auth.role(), current_setting('role', true), '') <> 'service_role'
    and not public.is_room_member(p_room_id) then
    return null;
  end if;

  perform pg_advisory_xact_lock(hashtext(p_room_id::text || '_promote'));

  select * into v_room from public.game_rooms where id = p_room_id for update;
  if not found or v_room.status not in ('waiting', 'playing') then
    return null;
  end if;

  if exists (
    select 1 from public.room_players rp
    where rp.room_id = p_room_id
      and rp.player_id = v_room.host_id
      and rp.is_online = true
      and rp.voluntary_left_at is null
      and rp.last_seen > v_now - v_grace
  ) then
    return null;
  end if;

  select rp.player_id into v_new_host_id
  from public.room_players rp
  where rp.room_id = p_room_id
    and rp.player_id <> v_room.host_id
    and rp.is_online = true
    and rp.voluntary_left_at is null
    and rp.last_seen > v_now - v_grace
  order by rp.joined_at asc
  limit 1;

  if v_new_host_id is null then return null; end if;

  v_next_state := v_room.game_state;
  if v_next_state is not null and jsonb_typeof(v_next_state) = 'object' then
    v_next_state := jsonb_set(v_next_state, '{hostId}', to_jsonb(v_new_host_id::text), true);
  end if;

  update public.game_rooms
  set host_id = v_new_host_id,
      game_state = v_next_state,
      action_seq = action_seq + 1,
      state_updated_at = v_now
  where id = p_room_id;

  update public.room_players
  set is_host = (player_id = v_new_host_id)
  where room_id = p_room_id;

  return v_new_host_id;
end;
$$;

create or replace function public.player_heartbeat(p_room_id uuid, p_device_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_result jsonb;
  v_player public.room_players%rowtype;
  v_next_state jsonb;
  v_room public.game_rooms%rowtype;
  v_promoted_host uuid;
  v_now timestamptz := timezone('utc', now());
begin
  if v_uid is null or nullif(trim(p_device_id), '') is null then
    return jsonb_build_object('processed', false, 'device_conflict', false);
  end if;

  v_result := public.process_room_absences(p_room_id);
  if coalesce((v_result ->> 'terminated')::boolean, false) then
    return v_result || jsonb_build_object('device_conflict', false);
  end if;

  select * into v_player
  from public.room_players
  where room_id = p_room_id and player_id = v_uid
  for update;

  if not found then
    return v_result || jsonb_build_object('device_conflict', false, 'membership_missing', true);
  end if;

  if v_player.active_device_id is distinct from p_device_id
    and v_player.active_device_id is not null
    and v_player.is_online then
    return v_result || jsonb_build_object('device_conflict', true);
  end if;

  if not v_player.is_online
    or v_player.active_device_id is distinct from p_device_id
    or v_player.voluntary_left_at is not null
    or v_player.last_seen < v_now - interval '10 seconds' then
    update public.room_players
    set active_device_id = p_device_id,
        is_online = true,
        voluntary_left_at = null,
        last_seen = v_now
    where room_id = p_room_id and player_id = v_uid;
  end if;

  select * into v_room from public.game_rooms where id = p_room_id for update;
  if found and v_room.status = 'playing' and v_room.game_state is not null then
    v_next_state := public.unmark_player_bot_in_game_state(
      v_room.game_state, v_uid::text, v_room.game_type
    );
    if v_next_state is distinct from v_room.game_state then
      update public.game_rooms
      set game_state = v_next_state,
          action_seq = action_seq + 1,
          state_updated_at = v_now
      where id = p_room_id;
    elsif coalesce((v_result ->> 'bot_takeovers')::int, 0) > 0 then
      update public.game_rooms
      set action_seq = action_seq + 1,
          state_updated_at = v_now
      where id = p_room_id;
    end if;
  end if;

  v_promoted_host := public.promote_new_host(p_room_id);

  return v_result || jsonb_build_object(
    'device_conflict', false,
    'promoted_host', v_promoted_host
  );
end;
$$;

create or replace function public.claim_room_device(p_room_id uuid, p_device_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_player public.room_players%rowtype;
  v_room public.game_rooms%rowtype;
  v_next_state jsonb;
  v_now timestamptz := timezone('utc', now());
begin
  if v_uid is null or nullif(trim(p_device_id), '') is null then
    return jsonb_build_object('claimed', false, 'reason', 'UNAUTHENTICATED');
  end if;

  perform pg_advisory_xact_lock(hashtext('online-device:' || v_uid::text));
  perform public.process_room_absences(p_room_id);

  select * into v_room from public.game_rooms where id = p_room_id for update;
  select * into v_player
  from public.room_players
  where room_id = p_room_id and player_id = v_uid
  for update;

  if not found or v_room.status not in ('waiting', 'playing') then
    return jsonb_build_object('claimed', false, 'reason', 'ROOM_UNAVAILABLE');
  end if;

  if v_player.active_device_id is distinct from p_device_id
    and v_player.active_device_id is not null
    and v_player.is_online
    and v_player.last_seen >= v_now - interval '20 seconds' then
    return jsonb_build_object('claimed', false, 'reason', 'ACTIVE_ON_ANOTHER_DEVICE');
  end if;

  update public.room_players
  set active_device_id = p_device_id,
      is_online = true,
      voluntary_left_at = null,
      last_seen = v_now
  where room_id = p_room_id and player_id = v_uid;

  if v_room.status = 'playing' and v_room.game_state is not null then
    v_next_state := public.unmark_player_bot_in_game_state(
      v_room.game_state, v_uid::text, v_room.game_type
    );
    if v_next_state is distinct from v_room.game_state then
      update public.game_rooms
      set game_state = v_next_state,
          action_seq = action_seq + 1,
          state_updated_at = v_now
      where id = p_room_id;
    end if;
  end if;

  perform public.promote_new_host(p_room_id);
  return jsonb_build_object('claimed', true);
end;
$$;

create or replace function public.estimation_validate_turn(
  p_action text,
  p_payload jsonb,
  p_actor_uid uuid,
  p_state jsonb,
  p_is_host boolean
)
returns void
language plpgsql
stable
set search_path = public
as $$
declare
  v_phase text := coalesce(p_state ->> 'phase', 'lobby');
  v_player_id text;
  v_seat int;
  v_turn_seat int;
  v_auction_seat int;
  v_deadline bigint;
  v_scoring_deadline bigint;
  v_now_ms bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
  v_host_id text := coalesce(p_state ->> 'hostId', '');
begin
  if public.estimation_actor_seat(p_state, p_actor_uid) < 0 then
    if p_action = 'startGame'
      and p_is_host
      and v_phase in ('waiting', 'lobby')
      and jsonb_array_length(coalesce(p_state -> 'players', '[]'::jsonb)) = 0 then
      return;
    else
      raise exception 'ACTOR_NOT_IN_GAME';
    end if;
  end if;

  v_player_id := public.resolve_acting_player_id(p_actor_uid, p_payload, p_state, p_is_host);
  if v_player_id <> p_actor_uid::text and not p_is_host then
    raise exception 'PROXY_NOT_ALLOWED';
  end if;
  if v_player_id <> p_actor_uid::text
    and not public.is_proxy_bot_seat(p_state, v_player_id) then
    raise exception 'PROXY_NOT_ALLOWED';
  end if;

  v_seat := public.estimation_player_seat(p_state, v_player_id);
  if v_seat < 0 then raise exception 'ACTOR_NOT_IN_GAME'; end if;

  case p_action
    when 'startGame', 'changeTheme' then
      if not p_is_host then raise exception 'HOST_ONLY'; end if;
    when 'nextRound' then
      if v_phase <> 'scoring' then raise exception 'WRONG_PHASE'; end if;
      v_scoring_deadline := coalesce((p_state ->> 'scoringDeadlineEpochMs')::bigint, 0);
      if not p_is_host
        and not (v_host_id <> '' and public.is_proxy_bot_seat(p_state, v_host_id))
        and not (v_scoring_deadline > 0 and v_now_ms + 250 >= v_scoring_deadline) then
        raise exception 'HOST_ONLY';
      end if;
    when 'submitBid', 'passBid' then
      if v_phase <> 'auction' then raise exception 'WRONG_PHASE'; end if;
      v_auction_seat := coalesce((p_state ->> 'auctionTurnSeatIndex')::int, -1);
      if v_seat <> v_auction_seat then raise exception 'NOT_YOUR_TURN'; end if;
    when 'submitDashCall' then
      if v_phase <> 'dashCall' then raise exception 'WRONG_PHASE'; end if;
      v_turn_seat := coalesce((p_state ->> 'currentPlayerSeatIndex')::int, -1);
      if v_seat <> v_turn_seat then raise exception 'NOT_YOUR_TURN'; end if;
    when 'submitDeclaration' then
      if v_phase <> 'declarations' then raise exception 'WRONG_PHASE'; end if;
      v_turn_seat := coalesce((p_state ->> 'currentPlayerSeatIndex')::int, -1);
      if v_seat <> v_turn_seat then raise exception 'NOT_YOUR_TURN'; end if;
    when 'playCard' then
      if v_phase <> 'trickTaking' then raise exception 'WRONG_PHASE'; end if;
      v_turn_seat := coalesce((p_state ->> 'currentPlayerSeatIndex')::int, -1);
      if v_seat <> v_turn_seat then raise exception 'NOT_YOUR_TURN'; end if;
    when 'timeoutTurn' then
      if v_phase not in ('dashCall', 'auction', 'declarations', 'trickTaking') then
        raise exception 'WRONG_PHASE';
      end if;
      v_deadline := coalesce((p_state ->> 'turnDeadlineEpochMs')::bigint, 0);
      if v_deadline <= 0 or v_now_ms + 250 < v_deadline then
        raise exception 'TURN_NOT_EXPIRED';
      end if;
    when 'confirmNoVoid', 'unready', 'approveRedeal', 'rejectRedeal' then
      if v_phase <> 'voidCheck' then raise exception 'WRONG_PHASE'; end if;
    when 'sendReaction', 'triggerEarthquake', 'requestStateSync', 'processBots' then
      null;
    else
      raise exception 'UNKNOWN_ACTION';
  end case;
end;
$$;

create or replace function public.ninety_nine_validate_turn(
  p_action text,
  p_payload jsonb,
  p_actor_uid uuid,
  p_state jsonb,
  p_is_host boolean
)
returns void
language plpgsql
stable
set search_path = public
as $$
declare
  v_phase text := coalesce(p_state ->> 'phase', 'waiting');
  v_turn_idx int := coalesce((p_state ->> 'currentPlayerIndex')::int, -1);
  v_player_id text;
  v_actor_idx int;
  v_host text := coalesce(p_state ->> 'hostId', '');
  v_deadline bigint;
  v_scoring_deadline bigint;
  v_now_ms bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
begin
  if public.mode_actor_index(p_state, p_actor_uid) < 0 then
    if p_action = 'startGame'
      and p_is_host
      and v_phase in ('waiting', 'lobby')
      and jsonb_array_length(coalesce(p_state -> 'players', '[]'::jsonb)) = 0 then
      return;
    else
      raise exception 'ACTOR_NOT_IN_GAME';
    end if;
  end if;

  v_player_id := public.resolve_acting_player_id(p_actor_uid, p_payload, p_state, p_is_host);
  if v_player_id <> p_actor_uid::text and not p_is_host then
    raise exception 'PROXY_NOT_ALLOWED';
  end if;
  if v_player_id <> p_actor_uid::text
    and not public.is_proxy_bot_seat(p_state, v_player_id) then
    raise exception 'PROXY_NOT_ALLOWED';
  end if;

  v_actor_idx := public.player_index_in_state(p_state, v_player_id);
  if v_actor_idx < 0 then raise exception 'ACTOR_NOT_IN_GAME'; end if;

  case p_action
    when 'startGame', 'changeTheme' then
      if not p_is_host and v_host <> '' and v_host <> p_actor_uid::text then
        raise exception 'HOST_ONLY';
      end if;
    when 'nextRound' then
      if v_phase <> 'roundFinished' then raise exception 'WRONG_PHASE'; end if;
      v_scoring_deadline := coalesce((p_state ->> 'scoringDeadlineEpochMs')::bigint, 0);
      if not p_is_host
        and v_host <> p_actor_uid::text
        and not (v_host <> '' and public.is_proxy_bot_seat(p_state, v_host))
        and not (v_scoring_deadline > 0 and v_now_ms + 250 >= v_scoring_deadline) then
        raise exception 'HOST_ONLY';
      end if;
    when 'playCardNinetyNine' then
      if v_phase <> 'playing' then raise exception 'WRONG_PHASE'; end if;
      if v_actor_idx <> v_turn_idx then raise exception 'NOT_YOUR_TURN'; end if;
    when 'timeoutTurn' then
      if v_phase <> 'playing' then raise exception 'WRONG_PHASE'; end if;
      v_deadline := coalesce((p_state ->> 'turnDeadlineEpochMs')::bigint, 0);
      if v_deadline <= 0 or v_now_ms + 250 < v_deadline then
        raise exception 'TURN_NOT_EXPIRED';
      end if;
    when 'sendReaction', 'triggerEarthquake', 'requestStateSync', 'processBots' then
      null;
    else
      raise exception 'UNKNOWN_ACTION';
  end case;
end;
$$;

create or replace function public.basra_validate_turn(
  p_action text,
  p_payload jsonb,
  p_actor_uid uuid,
  p_state jsonb,
  p_is_host boolean
)
returns void
language plpgsql
stable
set search_path = public
as $$
declare
  v_phase text := coalesce(p_state ->> 'phase', 'waiting');
  v_turn_idx int := coalesce((p_state ->> 'currentPlayerIndex')::int, -1);
  v_player_id text;
  v_actor_idx int;
  v_host text := coalesce(p_state ->> 'hostId', '');
  v_deadline bigint;
  v_scoring_deadline bigint;
  v_now_ms bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
begin
  if public.mode_actor_index(p_state, p_actor_uid) < 0 then
    if p_action = 'startGame'
      and p_is_host
      and v_phase in ('waiting', 'lobby')
      and jsonb_array_length(coalesce(p_state -> 'players', '[]'::jsonb)) = 0 then
      return;
    else
      raise exception 'ACTOR_NOT_IN_GAME';
    end if;
  end if;

  v_player_id := public.resolve_acting_player_id(p_actor_uid, p_payload, p_state, p_is_host);
  if v_player_id <> p_actor_uid::text and not p_is_host then
    raise exception 'PROXY_NOT_ALLOWED';
  end if;
  if v_player_id <> p_actor_uid::text
    and not public.is_proxy_bot_seat(p_state, v_player_id) then
    raise exception 'PROXY_NOT_ALLOWED';
  end if;

  v_actor_idx := public.player_index_in_state(p_state, v_player_id);
  if v_actor_idx < 0 then raise exception 'ACTOR_NOT_IN_GAME'; end if;

  case p_action
    when 'startGame', 'changeTheme' then
      if not p_is_host and v_host <> '' and v_host <> p_actor_uid::text then
        raise exception 'HOST_ONLY';
      end if;
    when 'nextRound' then
      if v_phase <> 'roundFinished' then raise exception 'WRONG_PHASE'; end if;
      v_scoring_deadline := coalesce((p_state ->> 'scoringDeadlineEpochMs')::bigint, 0);
      if not p_is_host
        and v_host <> p_actor_uid::text
        and not (v_host <> '' and public.is_proxy_bot_seat(p_state, v_host))
        and not (v_scoring_deadline > 0 and v_now_ms + 250 >= v_scoring_deadline) then
        raise exception 'HOST_ONLY';
      end if;
    when 'playCardBasra' then
      if v_phase <> 'playing' then raise exception 'WRONG_PHASE'; end if;
      if v_actor_idx <> v_turn_idx then raise exception 'NOT_YOUR_TURN'; end if;
    when 'timeoutTurn' then
      if v_phase <> 'playing' then raise exception 'WRONG_PHASE'; end if;
      v_deadline := coalesce((p_state ->> 'turnDeadlineEpochMs')::bigint, 0);
      if v_deadline <= 0 or v_now_ms + 250 < v_deadline then
        raise exception 'TURN_NOT_EXPIRED';
      end if;
    when 'sendReaction', 'triggerEarthquake', 'requestStateSync', 'processBots' then
      null;
    else
      raise exception 'UNKNOWN_ACTION';
  end case;
end;
$$;

create or replace function public.apply_game_action(
  p_room_id uuid,
  p_actor_uid uuid,
  p_action text,
  p_payload jsonb default '{}'::jsonb,
  p_action_id uuid default null,
  p_expected_seq bigint default null,
  p_next_public_state jsonb default null,
  p_hand_updates jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room public.game_rooms%rowtype;
  v_cached jsonb;
  v_current_state jsonb;
  v_is_host boolean;
  v_new_seq bigint;
  v_result jsonb;
  v_hand_key text;
  v_hand_val jsonb;
  v_player_id uuid;
  v_new_status text;
  v_caller_hand jsonb := '[]'::jsonb;
begin
  if coalesce(auth.role(), current_setting('role', true), '') <> 'service_role' then
    raise exception 'SERVICE_ROLE_ONLY';
  end if;
  if p_action_id is null then raise exception 'ACTION_ID_REQUIRED'; end if;
  if length(p_action) > 64 then raise exception 'ACTION_TOO_LONG'; end if;
  if octet_length(coalesce(p_payload, '{}'::jsonb)::text) > 8192 then
    raise exception 'PAYLOAD_TOO_LARGE';
  end if;
  if not public.is_room_member_for_uid(p_room_id, p_actor_uid) then
    raise exception 'NOT_ROOM_MEMBER';
  end if;

  perform public.check_action_rate_limit(p_room_id, p_actor_uid);

  select result into v_cached
  from public.game_action_log
  where room_id = p_room_id and action_id = p_action_id;

  if found then
    select coalesce(pph.hand_cards, '[]'::jsonb) into v_caller_hand
    from public.player_private_hands pph
    where pph.room_id = p_room_id and pph.player_id = p_actor_uid;

    return v_cached || jsonb_build_object(
      'idempotent', true,
      'privateHand', coalesce(v_caller_hand, '[]'::jsonb)
    );
  end if;

  select * into v_room from public.game_rooms where id = p_room_id for update;
  if not found then raise exception 'ROOM_NOT_FOUND'; end if;

  v_is_host := v_room.host_id = p_actor_uid;
  v_current_state := coalesce(v_room.game_state, '{}'::jsonb);
  if v_current_state is null or v_current_state = 'null'::jsonb or jsonb_typeof(v_current_state) <> 'object' then
    v_current_state := '{}'::jsonb;
  end if;

  if p_expected_seq is not null and p_expected_seq <> v_room.action_seq then
    raise exception 'SEQ_MISMATCH';
  end if;

  if v_room.game_type in ('kotchina', 'estimation') then
    perform public.estimation_validate_turn(p_action, p_payload, p_actor_uid, v_current_state, v_is_host);
  elsif v_room.game_type in ('ninety_nine', '99') then
    perform public.ninety_nine_validate_turn(p_action, p_payload, p_actor_uid, v_current_state, v_is_host);
  elsif v_room.game_type = 'basra' then
    perform public.basra_validate_turn(p_action, p_payload, p_actor_uid, v_current_state, v_is_host);
  end if;

  if p_next_public_state is null then raise exception 'NEXT_STATE_REQUIRED'; end if;

  v_new_seq := v_room.action_seq + 1;

  v_new_status := case
    when (p_next_public_state ->> 'phase') in ('matchEnd', 'finished') then 'finished'
    when (p_next_public_state ->> 'phase') in (
      'dealing', 'voidCheck', 'dashCall', 'auction', 'declarations',
      'trickTaking', 'scoring', 'playing', 'roundFinished'
    ) then 'playing'
    else v_room.status
  end;

  if p_next_public_state ? 'deck' and jsonb_typeof(p_next_public_state -> 'deck') = 'array' then
    insert into public.game_room_authority_secrets (room_id, deck, updated_at)
    values (p_room_id, p_next_public_state -> 'deck', timezone('utc', now()))
    on conflict (room_id) do update set deck = excluded.deck, updated_at = excluded.updated_at;
  end if;

  update public.game_rooms
  set game_state = public.sanitize_game_state_json(p_next_public_state),
      state_updated_at = timezone('utc', now()),
      action_seq = v_new_seq,
      status = v_new_status
  where id = p_room_id;

  if v_new_status = 'finished' and v_room.status <> 'finished' then
    perform public.award_authority_match_xp(p_room_id, v_room.game_type, p_next_public_state);
  end if;

  for v_hand_key, v_hand_val in select key, value from jsonb_each(coalesce(p_hand_updates, '{}'::jsonb)) loop
    if v_hand_key !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      continue;
    end if;
    v_player_id := v_hand_key::uuid;
    if jsonb_typeof(v_hand_val) <> 'array' then raise exception 'INVALID_HAND_UPDATE'; end if;
    insert into public.player_private_hands (room_id, player_id, hand_cards, updated_at)
    values (p_room_id, v_player_id, v_hand_val, timezone('utc', now()))
    on conflict (room_id, player_id) do update
      set hand_cards = excluded.hand_cards, updated_at = excluded.updated_at;
  end loop;

  select coalesce(
    p_hand_updates -> p_actor_uid::text,
    (select pph.hand_cards from public.player_private_hands pph where pph.room_id = p_room_id and pph.player_id = p_actor_uid),
    '[]'::jsonb
  ) into v_caller_hand;

  v_result := jsonb_build_object(
    'ok', true,
    'seq', v_new_seq,
    'action', p_action,
    'playerId', p_actor_uid,
    'publicState', public.sanitize_game_state_json(p_next_public_state),
    'idempotent', false
  );

  insert into public.game_action_log (room_id, action_id, player_id, action, payload, seq, result)
  values (p_room_id, p_action_id, p_actor_uid, p_action, coalesce(p_payload, '{}'::jsonb), v_new_seq, v_result);

  return v_result || jsonb_build_object('privateHand', coalesce(v_caller_hand, '[]'::jsonb));
end;
$$;

create or replace function public.get_room_private_hands_for_host(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(auth.role(), current_setting('role', true), '') <> 'service_role' then
    raise exception 'SERVICE_ROLE_ONLY';
  end if;
  return coalesce(
    (select jsonb_object_agg(player_id::text, hand_cards) from public.player_private_hands where room_id = p_room_id),
    '{}'::jsonb
  );
end;
$$;

create or replace function public.save_game_state(p_room_id uuid, p_state jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(auth.role(), current_setting('role', true), '') <> 'service_role' then
    raise exception 'SERVICE_ROLE_ONLY';
  end if;
  update public.game_rooms
  set game_state = public.sanitize_game_state_json(p_state),
      state_updated_at = timezone('utc', now())
  where id = p_room_id;
end;
$$;

create or replace function public.save_player_hand(p_room_id uuid, p_player_id uuid, p_hand_cards jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(auth.role(), current_setting('role', true), '') <> 'service_role' then
    raise exception 'SERVICE_ROLE_ONLY';
  end if;
  insert into public.player_private_hands (room_id, player_id, hand_cards, updated_at)
  values (p_room_id, p_player_id, p_hand_cards, timezone('utc', now()))
  on conflict (room_id, player_id) do update
    set hand_cards = excluded.hand_cards, updated_at = excluded.updated_at;
end;
$$;

create or replace function public.sweep_stale_rooms()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room record;
  v_swept int := 0;
  v_now timestamptz := timezone('utc', now());
begin
  for v_room in
    select id from public.game_rooms
    where status in ('waiting', 'playing')
      and coalesce(state_updated_at, created_at) < v_now - interval '35 seconds'
    limit 100
  loop
    perform public.process_room_absences(v_room.id);
    v_swept := v_swept + 1;
  end loop;
  return jsonb_build_object('swept_rooms', v_swept);
end;
$$;

do $$
begin
  begin
    create extension if not exists pg_cron;
  exception when others then
    null;
  end;

  if exists (select 1 from pg_namespace where nspname = 'cron') then
    if not exists (select 1 from cron.job where jobname = 'sweep-stale-game-rooms') then
      perform cron.schedule(
        'sweep-stale-game-rooms',
        '* * * * *',
        $cron$select public.sweep_stale_rooms();$cron$
      );
    end if;
  end if;
end;
$$;

grant execute on function public.promote_new_host(uuid) to authenticated, service_role;
grant execute on function public.process_room_absences(uuid) to authenticated, service_role;
grant execute on function public.player_heartbeat(uuid, text) to authenticated, service_role;
grant execute on function public.claim_room_device(uuid, text) to authenticated, service_role;
