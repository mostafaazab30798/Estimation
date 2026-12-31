-- Production incident recovery:
--   * distinguish an intentional exit from a background/network disconnect;
--   * terminate a room as soon as every seated human intentionally exits;
--   * prevent and repair matchmaking rosters larger than room capacity;
--   * heal full matchmaking rooms that were left in the waiting state.

alter table public.room_players
  add column if not exists voluntary_left_at timestamptz;

create or replace function public.clear_voluntary_leave_on_online()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.is_online then
    new.voluntary_left_at := null;
  end if;
  return new;
end;
$$;

drop trigger if exists clear_voluntary_leave_on_online on public.room_players;
create trigger clear_voluntary_leave_on_online
before insert or update of is_online on public.room_players
for each row execute function public.clear_voluntary_leave_on_online();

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
      last_seen = timezone('utc', now()),
      voluntary_left_at = timezone('utc', now())
  where room_id = p_room_id
    and player_id = v_uid
    and (active_device_id = p_device_id or active_device_id is null);

  if not found then
    raise exception 'ACTIVE_ON_ANOTHER_DEVICE';
  end if;

  select count(*)::integer,
         count(*) filter (where voluntary_left_at is not null)::integer
  into v_total_humans, v_voluntary_leavers
  from public.room_players
  where room_id = p_room_id;

  if v_total_humans > 0 and v_voluntary_leavers = v_total_humans then
    update public.game_rooms
    set status = 'cancelled',
        matchmaking_state = 'none',
        bots_to_fill = 0,
        bot_yes_votes = 0,
        state_updated_at = timezone('utc', now())
    where id = p_room_id;

    update public.profiles p
    set online_ban_until = null,
        updated_at = timezone('utc', now())
    where p.id in (
      select rp.player_id from public.room_players rp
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
    'voluntary_leavers', v_voluntary_leavers
  );
end;
$$;

revoke all on function public.leave_active_game(uuid, text) from public;
grant execute on function public.leave_active_game(uuid, text) to authenticated;

-- Repair only waiting public queues. Players beyond the four earliest seats
-- are released to immediately re-enter a clean queue.
with overflow as (
  select id
  from (
    select rp.id,
           row_number() over (
             partition by rp.room_id order by rp.joined_at, rp.id
           ) as seat_number,
           gr.max_players
    from public.room_players rp
    join public.game_rooms gr on gr.id = rp.room_id
    where gr.room_kind = 'matchmaking' and gr.status = 'waiting'
  ) ranked
  where seat_number > max_players
)
delete from public.room_players rp
using overflow o
where rp.id = o.id;

create or replace function public.enforce_room_capacity()
returns trigger
language plpgsql
set search_path = public
as $$
declare
  v_room public.game_rooms%rowtype;
  v_count integer;
begin
  select * into v_room
  from public.game_rooms
  where id = new.room_id
  for update;

  if not found or v_room.status <> 'waiting' then
    raise exception 'ROOM_NOT_WAITING';
  end if;

  select count(*)::integer into v_count
  from public.room_players
  where room_id = new.room_id;

  if v_count >= v_room.max_players then
    raise exception 'ROOM_FULL';
  end if;
  return new;
end;
$$;

drop trigger if exists enforce_room_capacity on public.room_players;
create trigger enforce_room_capacity
before insert on public.room_players
for each row execute function public.enforce_room_capacity();

create or replace function public.start_full_matchmaking_room()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room public.game_rooms%rowtype;
begin
  select * into v_room
  from public.game_rooms
  where id = new.room_id
  for update;

  if v_room.room_kind = 'matchmaking'
    and v_room.status = 'waiting'
    and v_room.matchmaking_state in ('waiting', 'voting')
    and public.matchmaking_active_human_count(v_room.id) = v_room.max_players then
    delete from public.matchmaking_bot_votes where room_id = v_room.id;
    update public.game_rooms
    set matchmaking_state = 'starting',
        bots_to_fill = 0,
        bot_yes_votes = 0,
        bot_offer_version = bot_offer_version + 1,
        matchmaking_starting_at = timezone('utc', now()),
        matchmaking_updated_at = timezone('utc', now())
    where id = v_room.id;
  end if;
  return new;
end;
$$;

drop trigger if exists start_full_matchmaking_room on public.room_players;
create trigger start_full_matchmaking_room
after insert or update of is_online, last_seen on public.room_players
for each row execute function public.start_full_matchmaking_room();

update public.game_rooms gr
set matchmaking_state = 'starting',
    bots_to_fill = 0,
    bot_yes_votes = 0,
    bot_offer_version = bot_offer_version + 1,
    matchmaking_starting_at = timezone('utc', now()),
    matchmaking_updated_at = timezone('utc', now())
where gr.room_kind = 'matchmaking'
  and gr.status = 'waiting'
  and gr.matchmaking_state in ('waiting', 'voting')
  and public.matchmaking_active_human_count(gr.id) = gr.max_players;
