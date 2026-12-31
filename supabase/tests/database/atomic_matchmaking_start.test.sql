begin;
select plan(3);

select has_function(
  'public', 'start_matchmaking_room', array['uuid'],
  'approved matchmaking start RPC exists'
);

select ok(
  position(
    'apply_game_action(startGame)' in
    pg_get_functiondef('public.start_matchmaking_room(uuid)'::regprocedure)
  ) > 0,
  'the RPC delegates the playable transition to the authoritative action commit'
);

select ok(
  regexp_replace(
    lower(pg_get_functiondef(
      'public.start_matchmaking_room(uuid)'::regprocedure
    )),
    '\s+', ' ', 'g'
  ) not like '%set status = ''playing''%',
  'the validation RPC cannot publish playing without a game snapshot'
);

select * from finish();
rollback;
