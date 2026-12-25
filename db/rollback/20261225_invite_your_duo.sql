-- Undo db/migrations/20261225_invite_your_duo.sql. Signups stay; places, invite links
-- and friend counts are lost, so save waitlist_private.seats first if anyone has used them.
begin;
drop trigger waitlist_sync_seat on public.waitlist;
drop trigger waitlist_clear_seats on public.waitlist;
drop trigger waitlist_take_turn_to_join on public.waitlist;
drop trigger waitlist_take_turn on public.waitlist;
drop function public.join_waitlist(text, text, text, text, text, text);
drop function public.waitlist_place(text);
drop schema waitlist_private cascade;
notify pgrst, 'reload schema';
commit;
