-- Invite your duo: a place in the queue, an invite link, and a climb when friends join.
-- NOT APPLIED. Needs an independent review, then run it once against `seer-marketing`.
-- Undo with db/rollback/20261225_invite_your_duo.sql.
--
-- public.waitlist keeps its columns, policies and direct INSERT. Everything new lives
-- in a schema the API does not expose, reachable only through the two functions below.
begin;
set local lock_timeout = '5s';
-- Hold signups for the moment it takes to number the existing ones.
lock table public.waitlist in share row exclusive mode;

create schema waitlist_private;
revoke all on schema waitlist_private from public;

-- THE TWO NUMBERS TO CHANGE. Places are worked out when asked for, so running this again
-- with "create or replace view" and new numbers takes effect at once, page wording included.
create view waitlist_private.rules as select
  10 as places_per_friend,  -- how far each friend moves you up
  4  as friend_cap;         -- how many friends can move you

-- One row per signup. Emails and tokens are kept only as hashes.
create table waitlist_private.seats (
  seat       bigint generated always as identity primary key, -- order of joining; gaps are fine
  email_key  bytea not null unique,   -- the exact address, ignoring case
  person_key bytea not null,          -- the address without spaces, +tags or Gmail dots
  token_hash bytea unique,            -- null when joined without the invite page
  code       text unique,
  invited_by bigint references waitlist_private.seats (seat) on delete set null,
  friends    integer not null default 0 check (friends >= 0)
);
create index seats_invited_by on waitlist_private.seats (invited_by);
alter table waitlist_private.seats enable row level security;

-- The queue: your position among everyone still on the list, less your bonus. On a tie the
-- later joiner goes first, so a bonus of 10 passes the 10 people ahead of you.
create view waitlist_private.line as
  select s.*, r.places_per_friend * least(s.friends, r.friend_cap) as bonus
    from waitlist_private.seats s, waitlist_private.rules r;

create function waitlist_private.email_key(p_email text) returns bytea
language sql immutable set search_path = '' as $$
  select pg_catalog.sha256(pg_catalog.convert_to(lower(p_email), 'UTF8'));
$$;

create function waitlist_private.person_key(p_email text) returns bytea
language sql immutable set search_path = '' as $$
  select waitlist_private.email_key(
    case when p.domain in ('gmail.com', 'googlemail.com')
         then replace(p.name, '.', '') || '@gmail.com'
         else p.name || '@' || p.domain end)
  from (select split_part(split_part(e, '@', 1), '+', 1) as name, split_part(e, '@', 2) as domain
          from regexp_replace(lower(p_email), '\s', '', 'g') e) p;
$$;

-- One signup at a time, so seats are handed out in the order people can see them.
create function waitlist_private.take_turn() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  perform pg_catalog.pg_advisory_xact_lock(20261225, 1);
  return null;
end $$;

-- The same turn for an insert, taken once the row is ready so a slow request holds nobody up.
-- Visitors add one ordinary row per request; a second row or an outsized one ends the request.
-- Runs as the caller, to tell a visitor from the dashboard and from join_waitlist().
create function waitlist_private.take_turn_to_join() returns trigger
language plpgsql set search_path = '' as $$
begin
  if current_user in ('anon', 'authenticated') then
    if current_setting('waitlist.row_added', true) = 'yes' or pg_column_size(new) > 65536 then
      raise exception 'one signup at a time' using errcode = '22023';
    end if;
    perform set_config('waitlist.row_added', 'yes', true);
  end if;
  perform pg_advisory_xact_lock(20261225, 1);
  return new;
end $$;

-- Follows every change to public.waitlist, including plain inserts from older pages.
create function waitlist_private.sync_seat() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  gone_inviter bigint;
begin
  if tg_op = 'TRUNCATE' then
    delete from waitlist_private.seats;
  elsif tg_op = 'INSERT' then
    insert into waitlist_private.seats (email_key, person_key)
    values (waitlist_private.email_key(new.email), waitlist_private.person_key(new.email))
    on conflict (email_key) do nothing;
  elsif tg_op = 'UPDATE' then
    update waitlist_private.seats
       set email_key = waitlist_private.email_key(new.email),
           person_key = waitlist_private.person_key(new.email)
     where email_key = waitlist_private.email_key(old.email);
  else
    delete from waitlist_private.seats
     where email_key = waitlist_private.email_key(old.email)
    returning invited_by into gone_inviter;
    update waitlist_private.seats set friends = friends - 1 where seat = gone_inviter;
  end if;
  return null;
end $$;

insert into waitlist_private.seats (email_key, person_key)
select waitlist_private.email_key(email), waitlist_private.person_key(email)
  from public.waitlist order by created_at, email
on conflict (email_key) do nothing;

create trigger waitlist_take_turn before delete or update of email on public.waitlist
  for each statement execute function waitlist_private.take_turn();
create trigger waitlist_take_turn_to_join before insert on public.waitlist
  for each row execute function waitlist_private.take_turn_to_join();
create trigger waitlist_sync_seat after insert or delete or update of email on public.waitlist
  for each row execute function waitlist_private.sync_seat();
-- No turn here: TRUNCATE already holds the whole table, and waiting for a turn could deadlock.
create trigger waitlist_clear_seats after truncate on public.waitlist
  for each statement execute function waitlist_private.sync_seat();

-- What a token holder may see: their own place and nothing about anyone else.
-- Only people within one full bonus of you can swap places with you, so only they are read.
create function public.waitlist_place(p_token text) returns json
language sql stable security definer set search_path = '' as $$
  select json_build_object(
    'place', me.joined - ahead.passed + behind.passing,
    'climbed', ahead.passed + behind.would_pass - behind.passing,
    'friends', me.friends,
    'friend_cap', me.friend_cap,
    'code', me.code)
  from (select l.*, r.friend_cap, r.places_per_friend * r.friend_cap as max_bonus,
               (select count(*) from waitlist_private.seats o where o.seat <= l.seat) as joined
          from waitlist_private.line l, waitlist_private.rules r
         where p_token ~ '^[0-9a-f]{32}$'
           and l.token_hash = pg_catalog.sha256(pg_catalog.convert_to(p_token, 'UTF8'))) me,
  lateral (select count(*) filter (where o.gap <= me.bonus - o.bonus) as passed
             from (select bonus, row_number() over (order by seat desc) as gap
                     from waitlist_private.line where seat < me.seat
                    order by seat desc limit me.max_bonus) o) ahead,
  lateral (select count(*) filter (where o.gap <= o.bonus - me.bonus) as passing,
                  count(*) filter (where o.gap <= o.bonus) as would_pass -- had you no friends
             from (select bonus, row_number() over (order by seat) as gap
                     from waitlist_private.line where seat > me.seat
                    order by seat limit me.max_bonus) o) behind;
$$;

-- The page makes the token and keeps it on the device, so a signup whose reply was lost
-- can be retried. An address already on the list gets no token: the caller may not own it.
create function public.join_waitlist(
  p_email text, p_token text, p_invite text default null,
  p_source text default null, p_referrer text default null, p_user_agent text default null
) returns json
language plpgsql security definer set search_path = '' as $$
declare
  v_email text := btrim(p_email);
  v_hash bytea;
  v_me waitlist_private.seats;
  v_inviter bigint;
begin
  if v_email is null or length(v_email) > 254 or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'
     or p_token is null or p_token !~ '^[0-9a-f]{32}$' then
    raise exception 'invalid signup' using errcode = '22023';
  end if;
  v_hash := pg_catalog.sha256(pg_catalog.convert_to(p_token, 'UTF8'));
  perform pg_catalog.pg_advisory_xact_lock(20261225, 1);

  select * into v_me from waitlist_private.seats
   where email_key = waitlist_private.email_key(v_email);
  if found then
    if v_me.token_hash = v_hash then
      return json_build_object('status', 'joined', 'seat', public.waitlist_place(p_token));
    end if;
    return json_build_object('status', 'already');
  end if;

  begin
    insert into public.waitlist (email, source, referrer, user_agent)
    values (v_email, case when p_source in ('hero', 'mid', 'cta') then p_source else 'cta' end,
            left(p_referrer, 1000), left(p_user_agent, 1000));
  exception when unique_violation then
    return json_build_object('status', 'already');
  end;

  update waitlist_private.seats
     set token_hash = v_hash,
         code = left(replace(gen_random_uuid()::text, '-', ''), 12)
   where email_key = waitlist_private.email_key(v_email)
  returning * into v_me;

  -- Count the friend, unless it is the inviter's own address in another form. Refusing any
  -- other variant would tell the inviter that someone else is on the list. A bad code is
  -- ignored without saying so.
  select seat into v_inviter from waitlist_private.seats
   where code = p_invite and seat <> v_me.seat and person_key <> v_me.person_key;
  if found then
    update waitlist_private.seats set friends = friends + 1 where seat = v_inviter;
    update waitlist_private.seats set invited_by = v_inviter where seat = v_me.seat;
  end if;

  return json_build_object('status', 'joined', 'seat', public.waitlist_place(p_token));
end $$;

-- For the dashboard only: the queue in the order to let people in.
create view waitlist_private.queue as
  select row_number() over (order by l.joined - l.bonus, l.seat desc) as place,
         w.email, l.friends, w.created_at
    from (select *, row_number() over (order by seat) as joined from waitlist_private.line) l
    join public.waitlist w on waitlist_private.email_key(w.email) = l.email_key;

revoke all on all tables in schema waitlist_private from public, anon, authenticated;
revoke all on all functions in schema waitlist_private from public, anon, authenticated;
revoke all on function public.waitlist_place(text) from public, anon, authenticated;
revoke all on function public.join_waitlist(text, text, text, text, text, text) from public, anon, authenticated;
grant execute on function public.waitlist_place(text) to anon;
grant execute on function public.join_waitlist(text, text, text, text, text, text) to anon;

notify pgrst, 'reload schema';
commit;
