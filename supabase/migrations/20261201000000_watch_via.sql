-- Allow Done/Skip recorded from the Apple Watch companion (Sprint 5 second platform).
-- Same outcome row; `via` tells analysis whether logging happened on phone, reminder, or watch.

alter table public.outcomes drop constraint if exists outcomes_via_check;
alter table public.outcomes
  add constraint outcomes_via_check check (via is null or via in ('app', 'reminder', 'watch'));
