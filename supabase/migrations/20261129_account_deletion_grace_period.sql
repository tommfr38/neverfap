-- Account deletion with a 30-day grace period.
-- Applied to the NeverFap Supabase project on 2026-11-29.
--
-- Flow
--   1. The user re-enters their login on delete.html, which calls
--      request_account_deletion(). The account is only marked, not deleted.
--   2. Logging in while a deletion is pending redirects to
--      delete-pending.html, where "Cancel account deletion" calls
--      cancel_account_deletion().
--   3. A daily job calls purge_due_account_deletions(), which permanently
--      removes accounts whose request is 30+ days old.
--   4. While the deletion is pending, the owner can also delete right away:
--      delete-pending.html makes them type their 6-digit code by hand and
--      calls delete_account_now(code). The server checks the code again.
--      The operator can still delete any account at once from the admin panel.
--
-- This migration does not touch profiles.user_cookie. Drop it separately once
-- you no longer need it.

alter table public.profiles
  add column if not exists deletion_requested_at timestamptz;

create index if not exists profiles_deletion_requested_idx
  on public.profiles (deletion_requested_at)
  where deletion_requested_at is not null;

-- Mark the caller's account for deletion. Idempotent: asking again does not
-- restart the 30 days. Returns the date the account will be deleted.
create or replace function public.request_account_deletion()
returns timestamptz
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  requested timestamptz;
begin
  if uid is null then
    raise exception 'not authenticated';
  end if;

  insert into public.profiles (id) values (uid) on conflict (id) do nothing;

  update public.profiles
     set deletion_requested_at = coalesce(deletion_requested_at, now())
   where id = uid
   returning deletion_requested_at into requested;

  return requested + interval '30 days';
end;
$$;

-- Cancel the caller's pending deletion.
create or replace function public.cancel_account_deletion()
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    raise exception 'not authenticated';
  end if;

  update public.profiles
     set deletion_requested_at = null
   where id = auth.uid();
end;
$$;

-- Delete the caller's account immediately. Only works while a deletion is
-- pending, and only with the correct 6-digit code (profiles.user_cookie).
create or replace function public.delete_account_now(confirm_code text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  stored text;
  requested timestamptz;
begin
  if uid is null then
    raise exception 'not authenticated';
  end if;

  select user_cookie::text, deletion_requested_at
    into stored, requested
    from public.profiles
   where id = uid;

  if requested is null then
    raise exception 'deletion not requested';
  end if;

  if stored is null or btrim(stored) = '' or stored <> btrim(coalesce(confirm_code, '')) then
    raise exception 'wrong code';
  end if;

  delete from public.diary_entries where user_id = uid;
  delete from public.profiles where id = uid;
  delete from auth.users where id = uid;
end;
$$;

-- Permanently delete every account whose grace period has ended.
-- Diary and profile rows are removed explicitly so this works whether or not
-- the foreign keys cascade.
create or replace function public.purge_due_account_deletions()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  due uuid[];
begin
  select coalesce(array_agg(id), '{}')
    into due
    from public.profiles
   where deletion_requested_at is not null
     and deletion_requested_at <= now() - interval '30 days';

  delete from public.diary_entries where user_id = any(due);
  delete from public.profiles where id = any(due);
  delete from auth.users where id = any(due);

  return coalesce(array_length(due, 1), 0);
end;
$$;

revoke all on function public.request_account_deletion() from public, anon;
revoke all on function public.cancel_account_deletion() from public, anon;
revoke all on function public.delete_account_now(text) from public, anon;
revoke all on function public.purge_due_account_deletions() from public, anon, authenticated;
grant execute on function public.request_account_deletion() to authenticated;
grant execute on function public.cancel_account_deletion() to authenticated;
grant execute on function public.delete_account_now(text) to authenticated;

-- Run the purge every day at 03:15 UTC. Needs the pg_cron extension
-- (Dashboard > Database > Extensions > pg_cron). If you would rather not
-- enable it, run select public.purge_due_account_deletions(); by hand.
select cron.schedule(
  'purge-due-account-deletions',
  '15 3 * * *',
  $cron$select public.purge_due_account_deletions();$cron$
);
