-- Sprint 5: study mode.
--
-- A participant is in the study only after the study team enrolls them (study_enroll, run in the SQL editor).
-- Everyone else uses the app normally: their own reminder switch, daily limit, pause and free-time nudges.
--
-- The study lasts 7 days from start_date (in the participant's time zone):
--   day 1      'setup'     onboarding with reminders on (nudges and logging reminders); not counted
--   days 2-7   'on'/'off'  one of each in every pair (2-3, 4-5, 6-7), order random per participant.
--                          On 'on' days the phone sends a nudge when an eligible gap starts; on 'off' days
--                          it records the gap and sends nothing. Logging reminders ("How did it go?") follow
--                          the same rule: sent for picks made on 'on' and 'setup' days, not on 'off' days.
-- Turning it off: study_stop('P03') for one person, study_stop_all() for everyone, or the button on the app's
-- hidden developer screen (study_leave). After day 7 the app returns to normal by itself.

-- 1. Enrollment. Participants can read their own row but never write it.
create table public.study_enrollments (
  participant_id  uuid primary key references public.profiles (id) on delete cascade,
  label           text not null unique check (label ~ '^[A-Za-z0-9_-]{1,20}$'),    -- e.g. P01
  start_date      date not null,                                                     -- study day 1, local
  day_plan        text[] not null check (cardinality(day_plan) = 7
                                         and day_plan <@ array['setup', 'on', 'off']),
  enrolled_at     timestamptz not null default now(),
  ended_at        timestamptz,                                                       -- null = not stopped
  ended_by        text check (ended_by in ('team', 'app'))
);

alter table public.study_enrollments enable row level security;
create policy study_enrollments_select on public.study_enrollments for select to authenticated
  using (participant_id = (select auth.uid()));
revoke all on public.study_enrollments from anon, authenticated;
grant select on public.study_enrollments to authenticated;

-- Study day and condition for a participant at a moment. No row outside the study (not enrolled, stopped,
-- before day 1 or after day 7).
create function public.study_day_of(p_participant uuid, p_at timestamptz)
returns table (study_day integer, condition text)
language sql stable set search_path = '' as $$
  select d.n, e.day_plan[d.n]
  from public.study_enrollments e
  join public.profiles p on p.id = e.participant_id
  cross join lateral (select ((p_at at time zone coalesce(p.timezone, 'UTC'))::date - e.start_date + 1) as n) d
  where e.participant_id = p_participant
    and (e.ended_at is null or p_at < e.ended_at)
    and d.n between 1 and 7
$$;
revoke all on function public.study_day_of(uuid, timestamptz) from public, anon;
grant execute on function public.study_day_of(uuid, timestamptz) to authenticated;

-- Fills study_day / study_condition from the server's own plan, so the phone can't get them wrong.
create function public.stamp_study_day() returns trigger
language plpgsql set search_path = '' as $$
begin
  select s.study_day, s.condition into new.study_day, new.study_condition
  from public.study_day_of(new.participant_id, new.start_time) s;
  return new;
end;
$$;
revoke all on function public.stamp_study_day() from public, anon;

-- 2. Eligible gaps ("opportunities"), recorded by the phone on every study day, nudge or not.
--    Eligible: 10-30 usable minutes (gap minus transition time), inside waking hours, outside quiet hours,
--    at most two per day, from the uploaded calendar or the student's usual free times.
--    A row is written once the gap has started, with what the phone had planned for it.
--      nudge  scheduled  a nudge was set for the start of the gap ('on' day)
--             withheld   no nudge because of the day's condition ('off' day)
--             suppressed an 'on' day, but no nudge could be set (nudge_detail says why, e.g. no_permission)
--    The id is made on the phone from the gap itself, so a resend or a reinstall doesn't duplicate it.
create table public.study_opportunities (
  id               uuid primary key,
  participant_id   uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  start_time       timestamptz not null,
  minutes          smallint not null check (minutes between 10 and 480),
  usable_min       smallint not null check (usable_min between 0 and 480),
  source           text not null check (source in ('calendar', 'window')),
  window_id        uuid references public.reminder_windows (id) on delete set null,
  nudge            text not null check (nudge in ('scheduled', 'withheld', 'suppressed')),
  nudge_detail     text check (char_length(nudge_detail) <= 40),
  study_day        smallint,                -- set by the server
  study_condition  text,                    -- set by the server
  recorded_at      timestamptz not null default now()
);
create index study_opportunities_participant_idx on public.study_opportunities (participant_id, start_time);

create trigger study_opportunities_stamp before insert on public.study_opportunities
  for each row execute function public.stamp_study_day();

alter table public.study_opportunities enable row level security;
create policy study_opportunities_select on public.study_opportunities for select to authenticated
  using (participant_id = (select auth.uid()));
create policy study_opportunities_insert on public.study_opportunities for insert to authenticated
  with check (participant_id = (select auth.uid())
              and (window_id is null or exists (select 1 from public.reminder_windows w
                                                where w.id = window_id and w.participant_id = (select auth.uid()))));
revoke all on public.study_opportunities from anon;
revoke update, delete on public.study_opportunities from authenticated;

-- 3. Gaps: which opportunity a request belongs to, and the study day it falls on (set by the server).
--    origin 'study_reminder' = opened from a study nudge.
alter table public.gaps
  add column opportunity_id  uuid,
  add column study_day       smallint,
  add column study_condition text;
alter table public.gaps drop constraint gaps_origin_check;
alter table public.gaps add constraint gaps_origin_check
  check (origin in ('manual', 'calendar', 'window_reminder', 'study_reminder'));

create trigger gaps_stamp_study_day before insert on public.gaps
  for each row execute function public.stamp_study_day();

-- 4. Outcomes: when the student tapped Start. Done without Start still counts as started in the analysis.
alter table public.outcomes add column started_at timestamptz;

-- 5. Reminder events: can now be about a study nudge, and record more of what happened.
--      delivered      the nudge was still in Notification Center when the app next opened
--      dismissed      the student swiped the notification away
--      missed_reason  answer to "Missed the nudge?" (busy / bad_timing / didnt_want / didnt_see / no_answer)
alter table public.reminder_events
  add column opportunity_id uuid references public.study_opportunities (id) on delete cascade;
alter table public.reminder_events drop constraint reminder_events_about_one;
alter table public.reminder_events add constraint reminder_events_about_one
  check (num_nonnulls(outcome_id, window_id, opportunity_id) = 1);
alter table public.reminder_events drop constraint reminder_events_kind_check;
alter table public.reminder_events add constraint reminder_events_kind_check
  check (kind in ('scheduled', 'suppressed', 'opened', 'done', 'skip', 'snoozed',
                  'delivered', 'dismissed', 'missed_reason'));
create index reminder_events_opportunity_idx on public.reminder_events (opportunity_id);

drop policy reminder_events_insert on public.reminder_events;
create policy reminder_events_insert on public.reminder_events for insert to authenticated
  with check (participant_id = (select auth.uid())
              and (outcome_id is null or exists (select 1 from public.outcomes o
                                                 where o.id = outcome_id and o.participant_id = (select auth.uid())))
              and (window_id is null or exists (select 1 from public.reminder_windows w
                                                where w.id = window_id and w.participant_id = (select auth.uid())))
              and (opportunity_id is null or exists (select 1 from public.study_opportunities s
                                                     where s.id = opportunity_id and s.participant_id = (select auth.uid()))));

-- 6. Study team controls. Run these in the SQL editor; participants can't call them.

-- Enroll (or re-enroll, which restarts) one account. p_account is the email or the part before the @.
-- Day 1 defaults to today in the participant's time zone. p_plan overrides the random plan (for a pilot).
--   select study_enroll('alex@school.edu', 'P01');
--   select study_enroll('alex', 'P01', '2026-12-07');
--   select study_enroll('pilot1', 'T01', null, array['setup','on','off','on','off','on','off']);
create function public.study_enroll(p_account text, p_label text, p_start date default null, p_plan text[] default null)
returns text
language plpgsql set search_path = '' as $$
declare
  n       integer;
  uid     uuid;
  tz      text;
  v_start date;
  v_plan  text[];
begin
  select count(*), (array_agg(u.id))[1] into n, uid
  from auth.users u
  where lower(u.email) = lower(trim(p_account)) or lower(split_part(u.email, '@', 1)) = lower(trim(p_account));
  if n <> 1 then
    raise exception 'Expected one account matching %, found %', p_account, n;
  end if;

  select p.timezone into tz from public.profiles p where p.id = uid;
  v_start := coalesce(p_start, (now() at time zone coalesce(tz, 'UTC'))::date);

  if p_plan is null then
    v_plan := array['setup'];
    for i in 1..3 loop
      v_plan := v_plan || case when random() < 0.5 then array['on', 'off'] else array['off', 'on'] end;
    end loop;
  else
    v_plan := p_plan;
  end if;

  insert into public.study_enrollments (participant_id, label, start_date, day_plan)
  values (uid, p_label, v_start, v_plan)
  on conflict (participant_id) do update
    set label = excluded.label, start_date = excluded.start_date, day_plan = excluded.day_plan,
        enrolled_at = now(), ended_at = null, ended_by = null;

  return format('%s enrolled. Day 1 is %s (%s). Plan: %s',
                p_label, v_start, coalesce(tz, 'time zone not set yet: UTC'), array_to_string(v_plan, ', '));
end;
$$;

-- Stop one participant now. Their app returns to normal the next time it opens.
create function public.study_stop(p_label text)
returns integer
language sql set search_path = '' as $$
  with stopped as (
    update public.study_enrollments set ended_at = now(), ended_by = 'team'
    where label = p_label and ended_at is null
    returning 1
  )
  select count(*)::integer from stopped
$$;

-- Stop everyone now.
create function public.study_stop_all()
returns integer
language sql set search_path = '' as $$
  with stopped as (
    update public.study_enrollments set ended_at = now(), ended_by = 'team'
    where ended_at is null
    returning 1
  )
  select count(*)::integer from stopped
$$;

revoke all on function public.study_enroll(text, text, date, text[]) from public, anon, authenticated;
revoke all on function public.study_stop(text) from public, anon, authenticated;
revoke all on function public.study_stop_all() from public, anon, authenticated;

-- From the app's hidden developer screen: take the signed-in account out of the study.
create function public.study_leave()
returns void
language sql security definer set search_path = '' as $$
  update public.study_enrollments set ended_at = now(), ended_by = 'app'
  where participant_id = (select auth.uid()) and ended_at is null
$$;
revoke all on function public.study_leave() from public, anon;
grant execute on function public.study_leave() to authenticated;

-- Who is where today:  select * from study_status;
create view public.study_status with (security_invoker = true) as
select
  e.label,
  split_part(u.email, '@', 1)                                              as participant_code,
  e.start_date,
  e.day_plan,
  t.study_day                                                              as today_day,
  t.condition                                                              as today_condition,
  e.ended_at,
  e.ended_by,
  (select count(*) from public.study_opportunities o where o.participant_id = e.participant_id) as opportunities_logged,
  (select max(o.recorded_at) from public.study_opportunities o where o.participant_id = e.participant_id) as last_upload
from public.study_enrollments e
join auth.users u on u.id = e.participant_id
left join lateral public.study_day_of(e.participant_id, now()) t on true;
revoke all on public.study_status from anon, authenticated;

-- 7. Export: one row per eligible gap, with what the student did during it.
--    A request belongs to the gap when the phone tagged it, or (untagged) when it was made from 10 minutes
--    before the gap started until the gap ended.
--      started          a chosen card got Start, or was marked Done
--      missing_outcome  a card was chosen and still has no Done/Skip 24 hours after the gap started
create view public.export_opportunities with (security_invoker = true) as
select
  e.label                                                               as study_label,
  split_part(u.email, '@', 1)                                           as participant_code,
  op.participant_id,
  op.id                                                                 as opportunity_id,
  op.study_day,
  op.study_condition,
  case when op.study_day between 2 and 3 then 1
       when op.study_day between 4 and 5 then 2
       when op.study_day between 6 and 7 then 3 end                     as study_pair,
  op.start_time,                                                                          -- UTC
  (op.start_time at time zone coalesce(p.timezone, 'UTC'))              as start_local,
  op.minutes,
  op.usable_min,
  op.source,
  op.nudge,
  op.nudge_detail,
  coalesce(ev.delivered, false)                                         as nudge_delivered,
  coalesce(ev.opened, false)                                            as nudge_opened,
  coalesce(ev.dismissed, false)                                         as nudge_dismissed,
  ev.missed_reason,
  coalesce(r.sets, 0)                                                   as sets_requested,
  coalesce(r.sets, 0) > 0                                               as requested,
  coalesce(r.chosen, false)                                             as chosen,
  coalesce(r.started, false)                                            as started,
  coalesce(r.completed, false)                                          as completed,
  coalesce(r.skipped, false)                                            as skipped,
  coalesce(r.open_choice, false) and now() > op.start_time + interval '24 hours' as missing_outcome,
  coalesce(r.from_nudge, false)                                         as requested_from_nudge
from public.study_opportunities op
join public.profiles p on p.id = op.participant_id
join auth.users u      on u.id = op.participant_id
left join public.study_enrollments e on e.participant_id = op.participant_id
left join lateral (
  select bool_or(x.kind = 'delivered') as delivered,
         bool_or(x.kind = 'opened')    as opened,
         bool_or(x.kind = 'dismissed') as dismissed,
         (array_agg(x.detail order by x.at desc) filter (where x.kind = 'missed_reason'))[1] as missed_reason
  from public.reminder_events x
  where x.opportunity_id = op.id
) ev on true
left join lateral (
  select count(distinct ss.id)                                                              as sets,
         bool_or(o.chosen_suggestion_id is not null)                                        as chosen,
         bool_or(o.chosen_suggestion_id is not null and (o.started_at is not null or o.completed)) as started,
         bool_or(o.completed)                                                               as completed,
         bool_or(o.completed = false)                                                       as skipped,
         bool_or(o.chosen_suggestion_id is not null and o.completed is null)                as open_choice,
         bool_or(g.origin = 'study_reminder')                                               as from_nudge
  from public.gaps g
  join public.suggestion_sets ss on ss.gap_id = g.id
  left join public.outcomes o    on o.set_id = ss.id
  where g.participant_id = op.participant_id
    and (g.opportunity_id = op.id
         or (g.opportunity_id is null
             and g.created_at >= op.start_time - interval '10 minutes'
             and g.created_at <  op.start_time + make_interval(mins => op.minutes)))
) r on true;
revoke all on public.export_opportunities from anon, authenticated;

-- 8. export_suggestions: everything from before, plus the study columns at the end.
create or replace view public.export_suggestions with (security_invoker = true) as
select
  split_part(u.email, '@', 1)                                   as participant_code,
  ss.participant_id,
  ss.id                                                         as set_id,
  sg.id                                                         as suggestion_id,
  ss.created_at                                                 as set_created_at,       -- UTC
  (ss.created_at at time zone coalesce(p.timezone, 'UTC'))::date as set_local_date,
  g.start_time                                                  as gap_start_time,       -- UTC
  g.minutes                                                     as gap_minutes,
  g.energy                                                      as gap_energy,
  sg.position,
  array_to_string(sg.sources, '+')                              as sources,              -- e.g. 'A', 'A+C', 'A_fallback'
  sg.sources                                                    as sources_array,
  sg.activity_id,
  a.category                                                    as activity_category,
  a.priority                                                    as activity_priority,
  sg.title,
  sg.duration_min,
  sg.reason_text,
  sg.model,
  sg.latency_ms,
  sg.error,
  (o.id is not null)                                            as answered,             -- set got a choice or "none"
  (o.chosen_suggestion_id = sg.id)                              as chosen,
  (o.id is not null and o.chosen_suggestion_id is null)         as set_none_chosen,
  o.none_reason,
  case when o.chosen_suggestion_id = sg.id then o.completed end   as completed,
  case when o.chosen_suggestion_id = sg.id then o.skip_reason end as skip_reason,
  case when o.chosen_suggestion_id = sg.id then o.fit_rating end  as fit_rating,
  o.ts                                                          as outcome_ts,           -- UTC
  sg.generation,                                                                         -- model / fallback / list
  p.transition_min,                                                                      -- participant's current setting
  v.repeat_flag,
  v.similar_in_set,
  o.via                                                         as outcome_via,          -- app / reminder
  r.reminder_status,                                                                     -- scheduled / suppressed / null
  r.reminder_suppressed_why,
  coalesce(r.reminder_snoozes, 0)                               as reminder_snoozes,
  r.reminder_first_response,                                                             -- opened / done / skip / snoozed
  g.origin                                                      as gap_origin,           -- manual / calendar / window_reminder / study_reminder
  se.label                                                      as study_label,
  g.study_day,                                                                           -- 1-7, null outside the study
  g.study_condition,                                                                     -- setup / on / off
  g.opportunity_id                                              as gap_opportunity_id,
  case when o.chosen_suggestion_id = sg.id then o.started_at end as started_at,
  sg.description                                                                         -- the card's one-sentence text
from public.suggestions sg
join public.suggestion_sets ss on ss.id = sg.set_id
join public.profiles p         on p.id = ss.participant_id
join auth.users u              on u.id = ss.participant_id
join public.gaps g             on g.id = ss.gap_id
left join public.activities a  on a.id = sg.activity_id
left join public.outcomes o    on o.set_id = ss.id
left join public.suggestion_variety v on v.suggestion_id = sg.id
left join public.study_enrollments se on se.participant_id = ss.participant_id
left join lateral (
  select
    case when bool_or(e.kind = 'scheduled') then 'scheduled'
         when bool_or(e.kind = 'suppressed') then 'suppressed' end                    as reminder_status,
    (array_agg(e.detail order by e.at) filter (where e.kind = 'suppressed'))[1]       as reminder_suppressed_why,
    count(*) filter (where e.kind = 'snoozed')                                        as reminder_snoozes,
    (array_agg(e.kind order by e.at)
       filter (where e.kind in ('opened', 'done', 'skip', 'snoozed')))[1]             as reminder_first_response
  from public.reminder_events e
  where e.outcome_id = o.id
) r on true;

revoke all on public.export_suggestions from anon, authenticated;
