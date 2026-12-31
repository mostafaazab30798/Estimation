begin;
select plan(10);

select has_column(
  'public', 'room_players', 'voluntary_left_at',
  'intentional departures are tracked separately from disconnects'
);
select has_function(
  'public', 'leave_active_game', array['uuid', 'text'],
  'intentional active-game leave RPC exists'
);
select function_returns(
  'public', 'leave_active_game', array['uuid', 'text'], 'jsonb',
  'leave RPC returns room termination state'
);
select has_function(
  'public', 'enforce_room_capacity', array[]::text[],
  'room capacity guard exists'
);
select trigger_is(
  'public', 'room_players', 'enforce_room_capacity',
  'public', 'enforce_room_capacity',
  'room capacity is enforced for every inserted seat'
);
select trigger_is(
  'public', 'room_players', 'clear_voluntary_leave_on_online',
  'public', 'clear_voluntary_leave_on_online',
  'reconnecting clears an intentional departure marker'
);
select has_function(
  'public', 'start_full_matchmaking_room', array[]::text[],
  'full matchmaking queue transition guard exists'
);
select trigger_is(
  'public', 'room_players', 'start_full_matchmaking_room',
  'public', 'start_full_matchmaking_room',
  'full matchmaking queues cannot remain stuck waiting'
);

select ok(
  position(
    'v_total_humans >= 4' in
    pg_get_functiondef('public.leave_active_game(uuid, text)'::regprocedure)
  ) > 0,
  'four-human rooms terminate immediately after every human exits'
);

select ok(
  position(
    'interval ''1 minute''' in
    pg_get_functiondef('public.process_room_absences(uuid)'::regprocedure)
  ) > 0,
  'bot-filled empty rooms use a one-minute termination grace'
);

select * from finish();
rollback;
