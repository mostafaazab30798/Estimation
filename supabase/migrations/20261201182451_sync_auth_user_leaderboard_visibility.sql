create or replace function public.sync_auth_user_leaderboard_visibility()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.leaderboard_entries
  set is_listed = (
        coalesce(new.is_anonymous, false) = false
        and new.email is not null
        and trim(both from new.email) <> ''
      ),
      updated_at = timezone('utc', now())
  where id = new.id;
  return new;
end;
$$;

do $$
begin
  if not exists (
    select 1 from pg_trigger
    where tgname = 'trg_sync_auth_user_leaderboard_visibility'
      and tgrelid = 'auth.users'::regclass
  ) then
    create trigger trg_sync_auth_user_leaderboard_visibility
      after update of is_anonymous, email on auth.users
      for each row execute function public.sync_auth_user_leaderboard_visibility();
  end if;
end;
$$;

revoke all on function public.sync_auth_user_leaderboard_visibility()
  from public, anon, authenticated;
grant execute on function public.sync_auth_user_leaderboard_visibility()
  to service_role;
