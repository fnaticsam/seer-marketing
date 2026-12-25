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

-- One row per signup. Emails and tokens are kept only as hashes.
create table waitlist_private.seats (
  seat       bigint generated always as identity primary key, -- order of joining
  email_key  bytea not null unique,   -- the exact address, ignoring case
  person_key bytea not null,          -- the address without +tags or Gmail dots
  token_hash bytea unique,            -- null when joined without the invite page
  code       text unique,
  invited_by bigint references waitlist_private.seats (seat) on delete set null,
  friends    integer not null default 0 check (friends >= 0),
  -- Each friend is worth 10 places and only the first 4 move you, so nobody can be
  -- overtaken by anyone who joined more than 40 places behind them.
  rank_key   bigint generated always as (seat - 10 * least(friends, 4)) stored
);
create index seats_rank on waitlist_private.seats (rank_key, seat desc);
create index seats_person on waitlist_private.seats (person_key);
create index seats_invited_by on waitlist_private.seats (invited_by);
alter table waitlist_private.seats enable row level security;

create function waitlist_private.email_key(p_email text) returns bytea
language sql immutable set search_path = '' as $$
  select pg_catalog.sha256(pg_catalog.convert_to(lower(btrim(p_email)), 'UTF8'));
$$;

create function waitlist_private.person_key(p_email text) returns bytea
language sql immutable set search_path = '' as $$
  select waitlist_private.email_key(
    case when p.domain in ('gmail.com', 'googlemail.com')
         then replace(p.name, '.', '') || '@gmail.com'
         else p.name || '@' || p.domain end)
  from (select split_part(split_part(lower(btrim(p_email)), '@', 1), '+', 1) as name,
               split_part(lower(btrim(p_email)), '@', 2) as domain) p;
$$;

-- One signup at a time, so seats are handed out in the order people can see them.
create function waitlist_private.take_turn() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  perform pg_catalog.pg_advisory_xact_lock(20261225, 1);
  return null;
end $$;

-- Follows every change to public.waitlist, including plain inserts from older pages.
create function waitlist_private.sync_seat() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  gone_inviter bigint;
begin
  if tg_op = 'INSERT' then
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

create trigger waitlist_take_turn before insert or delete or update of email on public.waitlist
  for each statement execute function waitlist_private.take_turn();
create trigger waitlist_sync_seat after insert or delete or update of email on public.waitlist
  for each row execute function waitlist_private.sync_seat();

-- What a token holder may see: their own place and nothing about anyone else.
create function public.waitlist_place(p_token text) returns json
language sql stable security definer set search_path = '' as $$
  select json_build_object(
    'place', spot.place,
    'climbed', (select count(*) from waitlist_private.seats o
                 where o.seat <> me.seat
                   and (o.rank_key < me.seat or (o.rank_key = me.seat and o.seat > me.seat)))
               + 1 - spot.place,
    'friends', me.friends,
    'code', me.code)
  from waitlist_private.seats me,
  lateral (select count(*) + 1 as place from waitlist_private.seats o
            where o.rank_key < me.rank_key
               or (o.rank_key = me.rank_key and o.seat > me.seat)) spot
  where p_token ~ '^[0-9a-f]{32}$'
    and me.token_hash = pg_catalog.sha256(pg_catalog.convert_to(p_token, 'UTF8'));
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

  -- Count the friend once: not yourself, and not an address that is a variant of one
  -- already on the list. A bad code is ignored without saying so.
  select seat into v_inviter from waitlist_private.seats
   where code = p_invite and seat <> v_me.seat;
  if found and not exists (select 1 from waitlist_private.seats
                            where person_key = v_me.person_key and seat <> v_me.seat) then
    update waitlist_private.seats set friends = friends + 1 where seat = v_inviter;
    update waitlist_private.seats set invited_by = v_inviter where seat = v_me.seat;
  end if;

  return json_build_object('status', 'joined', 'seat', public.waitlist_place(p_token));
end $$;

-- For the dashboard only: the queue in the order to let people in.
create view waitlist_private.queue as
  select row_number() over (order by s.rank_key, s.seat desc) as place,
         w.email, s.friends, w.created_at
    from waitlist_private.seats s
    join public.waitlist w on waitlist_private.email_key(w.email) = s.email_key;

revoke all on all tables in schema waitlist_private from public, anon, authenticated;
revoke all on all functions in schema waitlist_private from public, anon, authenticated;
revoke all on function public.waitlist_place(text) from public, anon, authenticated;
revoke all on function public.join_waitlist(text, text, text, text, text, text) from public, anon, authenticated;
grant execute on function public.waitlist_place(text) to anon;
grant execute on function public.join_waitlist(text, text, text, text, text, text) to anon;

notify pgrst, 'reload schema';
commit;
