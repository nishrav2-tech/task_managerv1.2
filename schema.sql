-- =========================================================
-- Utopian CRM — Supabase schema
--
-- SAFE TO RE-RUN. This script is fully idempotent and purely
-- ADDITIVE: it creates what's missing, adds columns the app
-- now needs, and relaxes leftover constraints from older
-- versions of this schema. It never drops a column or a table,
-- so no existing data is lost.
--
-- Run the whole file in your Supabase SQL Editor, top to bottom.
-- Then copy config.example.js -> config.js with your URL + anon key.
-- =========================================================

create extension if not exists "pgcrypto";

-- ---------------------------------------------------------
-- users (team members using this CRM)
-- ---------------------------------------------------------
create table if not exists users (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  role        text,
  color_idx   int  not null default 0,
  created_at  timestamptz not null default now()
);
alter table users add column if not exists name       text;
alter table users add column if not exists role       text;
alter table users add column if not exists color_idx  int not null default 0;
alter table users add column if not exists created_at timestamptz not null default now();

-- ---------------------------------------------------------
-- properties (deals under evaluation / contract / closed)
-- ---------------------------------------------------------
create table if not exists properties (
  id           uuid primary key default gen_random_uuid(),
  property_id  text,
  county       text,
  state        text default 'TX',
  acres        numeric,
  buy_price    numeric,
  sell_price   numeric,
  closing_date date,
  notes        text,
  -- Funding tiers: profit-split bands measured in days after closing, e.g.
  --   [{"id":"...","days":45, "pctUs":75,"pctFunder":25},
  --    {"id":"...","days":90, "pctUs":70,"pctFunder":30},
  --    {"id":"...","days":300,"pctUs":45,"pctFunder":55}]
  -- days is the last day of the band; a band starts the day after the previous
  -- one ends, so the list above reads 0-45, 46-90, 91-300. Calendar dates are
  -- derived from closing_date at render time and deliberately not stored, so
  -- moving a closing date reshuffles the whole schedule automatically.
  -- Tiers saved under the older {name,date,percent,amount} model are migrated
  -- on read by the app.
  funding_schedule jsonb not null default '[]'::jsonb,
  -- Where the deal sits, for the Properties tab's filter — 'pre-closing'
  -- (the default), 'closed', or 'listed'. Deliberately just three states.
  status       text default 'pre-closing',
  -- Listing details: a Zillow URL plus a hand-entered daily saves/views log,
  -- e.g. [{"date":"2026-08-24","views":12,"saves":3}, ...]. One entry per
  -- calendar date; the app upserts by date rather than appending duplicates.
  listing_url   text,
  listing_url_2 text,
  ghl_url       text,
  land_portal_url text,
  listing_stats jsonb not null default '[]'::jsonb,
  -- Weekly agent check-in log: [{"date":"2026-09-14","agent":"Jane Doe",
  -- "note":"Two showings this week, no offers yet"}, ...]. One entry per
  -- calendar week (Sunday-start, same as audit_logs); the app upserts by
  -- week rather than appending a second entry for the same week.
  agent_log     jsonb not null default '[]'::jsonb,
  created_at   timestamptz not null default now()
);
alter table properties add column if not exists property_id  text;
alter table properties add column if not exists county       text;
alter table properties add column if not exists state        text default 'TX';
alter table properties add column if not exists acres        numeric;
alter table properties add column if not exists buy_price    numeric;
alter table properties add column if not exists sell_price   numeric;
alter table properties add column if not exists closing_date date;
alter table properties add column if not exists notes        text;
alter table properties add column if not exists funding_schedule jsonb not null default '[]'::jsonb;
alter table properties add column if not exists status        text default 'pre-closing';
alter table properties add column if not exists listing_url   text;
alter table properties add column if not exists listing_url_2 text;
alter table properties add column if not exists ghl_url       text;
alter table properties add column if not exists land_portal_url text;
alter table properties add column if not exists listing_stats jsonb not null default '[]'::jsonb;
alter table properties add column if not exists agent_log     jsonb not null default '[]'::jsonb;
-- Facebook Marketplace listing (2026-10-13): link + running-total readings
alter table properties add column if not exists fb_listing_url   text;
alter table properties add column if not exists fb_listing_stats jsonb not null default '[]'::jsonb;
-- Sold deals + Facebook quick replies (2026-10-16)
alter table properties add column if not exists sold_date   date;
alter table properties add column if not exists fb_snippets jsonb not null default '[]'::jsonb;
-- Facebook Marketplace info blurb (replaces fb_snippets, 2026-10-16)
alter table properties add column if not exists fb_info text;
alter table properties drop constraint if exists properties_status_check;
alter table properties add constraint properties_status_check check (status in ('pre-closing','closed','listed','sold'));
alter table properties add column if not exists created_at   timestamptz not null default now();

-- Existing rows predating the funding schedule get an empty list rather
-- than a null the app would have to defend against on every render.
update properties set funding_schedule = '[]'::jsonb where funding_schedule is null;
update properties set status = 'pre-closing' where status is null or status = 'new';
update properties set listing_stats = '[]'::jsonb where listing_stats is null;
update properties set agent_log = '[]'::jsonb where agent_log is null;

-- ---------------------------------------------------------
-- funding_templates (saved profit-split schedules, e.g. "Rooster Flow
-- Capital split" — reusable across properties from the funding tier editor)
-- ---------------------------------------------------------
create table if not exists funding_templates (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  tiers      jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default now()
);
alter table funding_templates add column if not exists name       text not null default '';
alter table funding_templates add column if not exists tiers      jsonb not null default '[]'::jsonb;
alter table funding_templates add column if not exists created_at timestamptz not null default now();

-- Optional: if your old "address" column has values you want carried
-- into the new "property_id" field, this COPIES them (the original
-- address column is left untouched either way):
--   update properties set property_id = address where property_id is null;

-- ---------------------------------------------------------
-- activity_entries / call_sessions  (2026-09-15)
-- The acquisitions manager's day-by-day log: every conversation and every
-- contract sent, plus clocked call sessions. Deliberately NOT a source for the
-- Lead Conversion KPI tiles — those come from GoHighLevel, and a second
-- hand-kept source for the same counts would double-count.
--
-- occurred_at carries the real time of day; log_date is the Central calendar
-- day it belongs to, kept as its own column so a late-evening entry can't
-- drift onto tomorrow the way a timestamp cast in the wrong zone would.
-- ---------------------------------------------------------
create table if not exists activity_entries (
  id           uuid primary key default gen_random_uuid(),
  log_date     date not null,
  occurred_at  timestamptz not null default now(),
  contact_name text not null,
  kind         text not null default 'conversation',
  notes        text,
  user_id      uuid,
  created_at   timestamptz not null default now()
);
alter table activity_entries drop constraint if exists activity_entries_kind_check;
alter table activity_entries add constraint activity_entries_kind_check
  check (kind in ('conversation','contract'));
create index if not exists activity_entries_date_idx on activity_entries(log_date desc);
create index if not exists activity_entries_name_idx on activity_entries(lower(contact_name));

-- Clock in / clock out. Any number of sessions a day; ended_at null means one
-- is running right now, which is also what stops a second clock-in.
create table if not exists call_sessions (
  id          uuid primary key default gen_random_uuid(),
  log_date    date not null,
  started_at  timestamptz not null default now(),
  ended_at    timestamptz,
  user_id     uuid,
  created_at  timestamptz not null default now()
);
create index if not exists call_sessions_date_idx on call_sessions(log_date desc);
create index if not exists call_sessions_open_idx on call_sessions(user_id) where ended_at is null;

-- campaign_sends  (2026-09-23)
-- Activity log -> Lead Generation: the daily campaign record. One row per SMS
-- campaign sent — the counties it went to, how many texts, and when. Same
-- log_date/sent_at split as activity_entries so a late send stays on its day.
create table if not exists campaign_sends (
  id          uuid primary key default gen_random_uuid(),
  log_date    date not null,
  sent_at     timestamptz not null default now(),
  counties    text[] not null default '{}',
  sms_count   integer not null default 0 check (sms_count >= 0),
  notes       text,
  user_id     uuid,
  created_at  timestamptz not null default now()
);
create index if not exists campaign_sends_date_idx on campaign_sends(log_date desc);

-- dept_log_entries  (2026-09-23)
-- Activity log -> Transaction Coordination & Closing ('tc') and Disposition
-- ('dispo'). One row per action, optionally tied to a property.
-- property_id deliberately has NO foreign key: prop_ref / prop_desc are a
-- snapshot of the Prop ID and county taken at logging time, so the history
-- survives the property being deleted.
create table if not exists dept_log_entries (
  id           uuid primary key default gen_random_uuid(),
  dept         text not null,
  log_date     date not null,
  occurred_at  timestamptz not null default now(),
  kind         text not null,
  detail       text,
  qty          integer check (qty is null or qty >= 0),
  property_id  text,
  prop_ref     text,
  prop_desc    text,
  notes        text,
  user_id      uuid,
  created_at   timestamptz not null default now()
);
create index if not exists dept_log_entries_dept_date_idx on dept_log_entries(dept, log_date desc);
create index if not exists dept_log_entries_prop_idx on dept_log_entries(property_id);

-- ---------------------------------------------------------
-- tasks (assigned to multiple users, optionally linked to a property)
-- ---------------------------------------------------------
create table if not exists tasks (
  id           uuid primary key default gen_random_uuid(),
  title        text not null,
  linked_id    uuid,
  linked_type  text,
  due_date     date,
  priority     text not null default 'medium',
  status       text not null default 'todo',
  notes        text,
  assignees    uuid[] not null default '{}',
  completed_at date,
  created_at   timestamptz not null default now()
);
alter table tasks add column if not exists title        text;
alter table tasks add column if not exists linked_id    uuid;
alter table tasks add column if not exists linked_type  text;
alter table tasks add column if not exists due_date     date;
alter table tasks add column if not exists priority     text not null default 'medium';
alter table tasks add column if not exists status       text not null default 'todo';
alter table tasks add column if not exists notes        text;
alter table tasks add column if not exists assignees    uuid[] not null default '{}';
-- REQUIRED by the app (marking a task done writes this). Without it,
-- every task save silently failed with "column completed_at not found".
alter table tasks add column if not exists completed_at date;
alter table tasks add column if not exists created_at   timestamptz not null default now();

create index if not exists idx_tasks_status    on tasks(status);
create index if not exists idx_tasks_due_date  on tasks(due_date);
create index if not exists idx_tasks_assignees on tasks using gin (assignees);

-- ---------------------------------------------------------
-- projects (business improvements: marketing, SOPs, tools, etc.)
-- ---------------------------------------------------------
create table if not exists projects (
  id           uuid primary key default gen_random_uuid(),
  title        text not null,
  category     text not null default 'Other',
  status       text not null default 'ideas',
  priority     text not null default 'medium',
  description  text,
  due_date     date,
  assignees    uuid[] not null default '{}',
  created_at   timestamptz not null default now()
);
alter table projects add column if not exists title       text;
alter table projects add column if not exists category    text not null default 'Other';
alter table projects add column if not exists status      text not null default 'ideas';
alter table projects add column if not exists priority    text not null default 'medium';
alter table projects add column if not exists description text;
alter table projects add column if not exists due_date    date;
alter table projects add column if not exists assignees   uuid[] not null default '{}';
alter table projects add column if not exists created_at  timestamptz not null default now();

create index if not exists idx_projects_status   on projects(status);
create index if not exists idx_projects_category on projects(category);

-- ---------------------------------------------------------
-- kpi_metrics (one row per metric — 7-day and 30-day totals)
-- ---------------------------------------------------------
create table if not exists kpi_metrics (
  id                uuid primary key default gen_random_uuid(),
  metric_key        text not null,
  trailing_7_value  integer not null default 0,
  trailing_30_value integer not null default 0,
  created_at        timestamptz not null default now()
);
alter table kpi_metrics add column if not exists metric_key        text;
alter table kpi_metrics add column if not exists trailing_7_value  integer not null default 0;
alter table kpi_metrics add column if not exists trailing_30_value integer not null default 0;
alter table kpi_metrics add column if not exists created_at        timestamptz not null default now();

create index if not exists idx_kpi_metrics_metric_key on kpi_metrics(metric_key);
-- One row per metric. Guarded: if legacy duplicate rows exist the script
-- keeps going and tells you, instead of aborting everything after it.
do $$
begin
  create unique index if not exists uq_kpi_metrics_metric_key on kpi_metrics(metric_key);
exception when others then
  raise notice 'Could not make kpi_metrics.metric_key unique (duplicate rows?): %', sqlerrm;
end $$;

-- ---------------------------------------------------------
-- kpi_meta (single row — the "last updated" stamp for the KPI section)
-- ---------------------------------------------------------
create table if not exists kpi_meta (
  id         uuid primary key default gen_random_uuid(),
  updated_at timestamptz not null default now()
);
alter table kpi_meta add column if not exists updated_at timestamptz not null default now();

-- ---------------------------------------------------------
-- kpi_entries (one hand-entered value per metric per day —
-- the trailing 7-day and 30-day figures on the dashboard are
-- summed from these, and any custom date range reads them too)
-- ---------------------------------------------------------
create table if not exists kpi_entries (
  id         uuid primary key default gen_random_uuid(),
  metric_key text not null,
  log_date   date not null,
  value      integer not null default 0,
  created_at timestamptz not null default now()
);
alter table kpi_entries add column if not exists metric_key text;
alter table kpi_entries add column if not exists log_date   date;
alter table kpi_entries add column if not exists value      integer not null default 0;
alter table kpi_entries add column if not exists created_at timestamptz not null default now();

create index if not exists idx_kpi_entries_log_date on kpi_entries(log_date);
create index if not exists idx_kpi_entries_metric_key on kpi_entries(metric_key);
-- One row per metric per day, so re-logging a day overwrites rather than
-- double-counting. Guarded the same way kpi_metrics is: duplicates from an
-- earlier run report themselves instead of aborting the rest of the script.
do $$
begin
  create unique index if not exists uq_kpi_entries_metric_day on kpi_entries(metric_key, log_date);
exception when others then
  raise notice 'Could not make kpi_entries (metric_key, log_date) unique (duplicate rows?): %', sqlerrm;
end $$;

-- ---------------------------------------------------------
-- increment_kpi_entry — atomic +=, for automated writers
-- ---------------------------------------------------------
-- Every value the app itself writes to kpi_entries is a plain overwrite
-- (see saveKpiEntry() in index.html) — the person editing a day's number
-- always means "this is now the total for that day."
--
-- Automated writers (the lead-entry-lag Edge Function, and anything else
-- that logs one event at a time rather than one human-typed daily total)
-- need the opposite: many small additions landing throughout the day
-- without clobbering each other. This function does that add atomically
-- inside Postgres, so two webhook calls arriving at the same instant both
-- still count. It's additive-only — safe only against a metric_key nobody
-- also edits by hand in the UI at the same time, or the two writers fight.
--
-- NOTE 2026-08-11: lead-entry-lag writes into scProcessHrs / scLeadsProcessed
-- (the existing "Hours processing those leads" pair) rather than dedicated
-- keys, on the team's confirmation that those are no longer hand-entered.
-- If manual entry into those two ever resumes, move the automation onto its
-- own keys first.
create or replace function increment_kpi_entry(p_metric_key text, p_log_date date, p_value numeric)
returns void
language sql
security definer
set search_path = public
as $$
  insert into kpi_entries (metric_key, log_date, value)
  values (p_metric_key, p_log_date, p_value)
  on conflict (metric_key, log_date)
  do update set value = kpi_entries.value + excluded.value;
$$;

-- ---------------------------------------------------------
-- KPI value type — durations are entered as fractional hours
-- ---------------------------------------------------------
-- kpi_entries.value started life as an integer, which was fine when every
-- metric was a count. The Lead Gen / Lead Conversion inputs now include hour
-- totals ("hours preparing offers"), which need decimals. Widening integer ->
-- numeric is a safe, in-place change: every existing whole number is preserved
-- exactly. This is guarded so re-running the script is harmless.
do $$
begin
  if exists (
    select 1 from information_schema.columns
    where table_schema='public' and table_name='kpi_entries'
      and column_name='value' and data_type in ('integer','bigint','smallint')
  ) then
    alter table kpi_entries alter column value type numeric using value::numeric;
    raise notice 'kpi_entries.value widened to numeric (existing values kept).';
  end if;
end $$;

-- ---------------------------------------------------------
-- Metric key renames — minutes/days inputs became hours
-- ---------------------------------------------------------
-- Five duration inputs were renamed when every duration standardised on hours.
-- These UPDATEs re-point existing rows at the new keys. Nothing is deleted:
-- only metric_key changes, and only for rows still using an old key.
--
--   scProcessMin -> scProcessHrs     offerPrepMin -> offerPrepHrs
--   ddStage2Days -> ddStage2Hrs      emdDays      -> emdHrs
--   hotBuyerDays -> hotBuyerHrs
--
-- IMPORTANT: the numbers themselves are NOT converted. A row that recorded 90
-- (meaning 90 minutes) will now read as 90 hours. Re-enter any such day; the
-- script deliberately does not guess at a conversion on your behalf.
do $$
declare
  renames text[][] := array[
    ['scProcessMin','scProcessHrs'],
    ['offerPrepMin','offerPrepHrs'],
    ['ddStage2Days','ddStage2Hrs'],
    ['emdDays','emdHrs'],
    ['hotBuyerDays','hotBuyerHrs']
  ];
  r text[];
  moved int;
  skipped int;
begin
  foreach r slice 1 in array renames loop
    -- Rename only where the new key isn't already taken for that day. Nothing
    -- is ever deleted: if both keys somehow hold a value for the same date,
    -- the old row is left exactly where it is and reported below, so you can
    -- decide which number is right rather than the script picking for you.
    update kpi_entries old_e
       set metric_key = r[2]
     where old_e.metric_key = r[1]
       and not exists (select 1 from kpi_entries new_e
                        where new_e.metric_key = r[2]
                          and new_e.log_date = old_e.log_date);
    get diagnostics moved = row_count;
    if moved > 0 then
      raise notice 'Renamed % kpi_entries rows: % -> %', moved, r[1], r[2];
    end if;

    select count(*) into skipped from kpi_entries where metric_key = r[1];
    if skipped > 0 then
      raise notice 'LEFT ALONE: % rows still on % (a % row already exists for those dates) — review manually.',
        skipped, r[1], r[2];
    end if;
  end loop;
end $$;

-- ---------------------------------------------------------
-- kpi_targets (the "expectations" set against each KPI)
-- ---------------------------------------------------------
-- Goals are firm-wide, not per-person: one row per KPI key, so a number set by
-- anyone is the number everyone sees. The app reads this table at boot and
-- upserts on the unique index below, which is what makes two people editing
-- the same goal converge instead of stacking duplicate rows.
--
-- Deleting a row is how a goal is cleared — a KPI with no row here simply
-- shows its value with no expectation attached.
create table if not exists kpi_targets (
  id           uuid primary key default gen_random_uuid(),
  kpi_key      text not null,
  target_value numeric,
  updated_at   timestamptz not null default now()
);
alter table kpi_targets add column if not exists kpi_key      text;
alter table kpi_targets add column if not exists target_value numeric;
alter table kpi_targets add column if not exists updated_at   timestamptz not null default now();
do $$
begin
  create unique index if not exists uq_kpi_targets_key on kpi_targets(kpi_key);
exception when others then
  raise notice 'Could not make kpi_targets.kpi_key unique (duplicate rows?): %', sqlerrm;
end $$;

-- ---------------------------------------------------------
-- Reference: the metric_key values the app writes to kpi_entries
-- ---------------------------------------------------------
-- Lead Generation:  smsSent, leadsProduced, hotLeadsProduced,
--                   scLeadsProcessed, scProcessHrs (also written automatically
--                   by lead-entry-lag — see increment_kpi_entry() above),
--                   offersPrepared, offerPrepHrs
-- Lead Conversion:  leadsContacted, firstContactHrs, leadsOfferedOn,
--                   contractsSent, contractSentHrs, contractsClosed,
--                   touchPoints, dealsProduced, conversationsHad
-- Due Diligence:    ddStage2Done, ddStage2Hrs, emdSubmitted, emdHrs,
--                   contractsExecuted, contractsCancelled          (section off)
-- Disposition:      buyerLeadsResponded, buyerRespHrs, outboundBuyerRuns,
--                   outboundBuyerHrs, propsHit8HotBuyers, hotBuyerHrs,
--                   propsListed, zillowSaves, fbHits               (section off)
--
-- No schema change is needed to switch sections on: metric_key is free text,
-- so the Due Diligence and Disposition inputs write to the same table the
-- moment those sections are re-enabled in index.html.

-- ---------------------------------------------------------
-- user_prefs (one row per team member — which tab they were
-- on, calendar position, KPI date range. Kept server-side so
-- these follow a person from laptop to phone.)
--
-- NOTE: which teammate a given browser is signed in as stays
-- in that browser's localStorage. It's the key used to find
-- the row below, so it can't live inside it.
-- ---------------------------------------------------------
create table if not exists user_prefs (
  user_id    uuid primary key,
  prefs      jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table user_prefs add column if not exists prefs      jsonb not null default '{}'::jsonb;
alter table user_prefs add column if not exists updated_at timestamptz not null default now();

-- NOTE: kpi_metrics is left in place untouched. The app no longer reads it —
-- the dashboard now sums kpi_entries instead — but your previously typed
-- 7-day/30-day totals are still sitting there if you want to reference them.

-- ---------------------------------------------------------
-- call_logs (Activity Log — one row per calendar day)
-- ---------------------------------------------------------
create table if not exists call_logs (
  id                 uuid primary key default gen_random_uuid(),
  log_date           date not null,
  calls_made         integer not null default 0,
  conversations_held integer not null default 0,
  offers_made        integer not null default 0,
  offers_accepted    integer not null default 0,
  not_interested     integer not null default 0,
  notes              text,
  created_at         timestamptz not null default now()
);
alter table call_logs add column if not exists log_date           date;
alter table call_logs add column if not exists calls_made         integer not null default 0;
alter table call_logs add column if not exists conversations_held integer not null default 0;
alter table call_logs add column if not exists offers_made        integer not null default 0;
alter table call_logs add column if not exists offers_accepted    integer not null default 0;
alter table call_logs add column if not exists not_interested     integer not null default 0;
alter table call_logs add column if not exists notes              text;
alter table call_logs add column if not exists created_at         timestamptz not null default now();

create index if not exists idx_call_logs_log_date on call_logs(log_date);
-- One row per calendar day.
do $$
begin
  create unique index if not exists uq_call_logs_log_date on call_logs(log_date);
exception when others then
  raise notice 'Could not make call_logs.log_date unique (duplicate rows?): %', sqlerrm;
end $$;

-- ---------------------------------------------------------
-- campaign_logs (Activity Log — any number of campaign touches per day)
-- ---------------------------------------------------------
create table if not exists campaign_logs (
  id              uuid primary key default gen_random_uuid(),
  log_date        date not null,
  campaign_name   text not null,
  channel         text,
  counties_hit    text,
  leads_generated integer,
  notes           text,
  created_at      timestamptz not null default now()
);
alter table campaign_logs add column if not exists log_date        date;
alter table campaign_logs add column if not exists campaign_name   text;
alter table campaign_logs add column if not exists channel         text;
alter table campaign_logs add column if not exists counties_hit    text;
alter table campaign_logs add column if not exists leads_generated integer;
alter table campaign_logs add column if not exists notes           text;
alter table campaign_logs add column if not exists created_at      timestamptz not null default now();

create index if not exists idx_campaign_logs_log_date on campaign_logs(log_date);

-- ---------------------------------------------------------
-- audit_standards (Audit log — one fixed reference note per section,
-- e.g. "1 call per 100 made". Set once, shown every week.)
-- ---------------------------------------------------------
create table if not exists audit_standards (
  id            uuid primary key default gen_random_uuid(),
  section       text not null,
  standard_text text,
  updated_at    timestamptz not null default now()
);
alter table audit_standards add column if not exists section       text;
alter table audit_standards add column if not exists standard_text text;
alter table audit_standards add column if not exists updated_at    timestamptz not null default now();

create index if not exists idx_audit_standards_section on audit_standards(section);
-- One row per section.
do $$
begin
  create unique index if not exists uq_audit_standards_section on audit_standards(section);
exception when others then
  raise notice 'Could not make audit_standards.section unique (duplicate rows?): %', sqlerrm;
end $$;

-- ---------------------------------------------------------
-- audit_logs (Audit log — one entry per section per calendar week,
-- week_start is the Sunday that week began)
-- ---------------------------------------------------------
create table if not exists audit_logs (
  id         uuid primary key default gen_random_uuid(),
  section    text not null,
  week_start date not null,
  notes      text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table audit_logs add column if not exists section    text;
alter table audit_logs add column if not exists week_start date;
alter table audit_logs add column if not exists notes      text;
alter table audit_logs add column if not exists created_at timestamptz not null default now();
alter table audit_logs add column if not exists updated_at timestamptz not null default now();

create index if not exists idx_audit_logs_section_week on audit_logs(section, week_start);
-- One row per section per week.
do $$
begin
  create unique index if not exists uq_audit_logs_section_week on audit_logs(section, week_start);
exception when others then
  raise notice 'Could not make audit_logs (section, week_start) unique (duplicate rows?): %', sqlerrm;
end $$;

-- =========================================================
-- REPAIR PASS — this is what fixes "new items won't save"
--
-- If you ever ran an earlier version of this schema, your tables
-- may still carry columns the app no longer writes (address,
-- status, assigned_to, ask_price, offer_price, arv_price, ...).
-- Any of those that are NOT NULL will reject every new row the
-- app inserts, because the app sends nothing for them. Postgres
-- returns "null value in column ... violates not-null constraint"
-- and the save fails.
--
-- The block below finds every leftover column on these tables
-- that the app doesn't write, and makes it nullable. Nothing is
-- dropped; existing values stay exactly where they are.
-- =========================================================
do $$
declare
  t   record;
  c   record;
  app_cols text[];
begin
  for t in
    select * from (values
      ('users',         array['id','name','role','color_idx','created_at']),
      ('properties',    array['id','property_id','county','state','acres','buy_price','sell_price','closing_date','notes','funding_schedule','status','listing_url','listing_url_2','listing_stats','agent_log','fb_listing_url','fb_listing_stats','sold_date','fb_snippets','fb_info','ghl_url','land_portal_url','under_contract_date','redfin_url','double_close','purchase_contract_date','purchase_contract_end','created_at']),
      ('funding_templates', array['id','name','tiers','created_at']),
      ('tasks',         array['id','title','linked_id','linked_type','due_date','priority','status','notes','assignees','completed_at','created_at']),
      ('projects',      array['id','title','category','status','priority','description','due_date','assignees','created_at']),
      ('kpi_metrics',   array['id','metric_key','trailing_7_value','trailing_30_value','created_at']),
      ('kpi_meta',      array['id','updated_at']),
      ('kpi_entries',   array['id','metric_key','log_date','value','created_at']),
      ('kpi_targets',   array['id','kpi_key','target_value','updated_at']),
      ('call_logs',     array['id','log_date','calls_made','conversations_held','offers_made','offers_accepted','not_interested','notes','created_at']),
      ('campaign_logs', array['id','log_date','campaign_name','channel','counties_hit','leads_generated','notes','created_at']),
      ('audit_standards', array['id','section','standard_text','updated_at']),
      ('audit_logs',      array['id','section','week_start','notes','created_at','updated_at'])
    ) as v(tbl, cols)
  loop
    app_cols := t.cols;

    -- 1. Make every leftover (non-app) column nullable.
    for c in
      select column_name
      from information_schema.columns
      where table_schema = 'public'
        and table_name   = t.tbl
        and is_nullable  = 'NO'
        and column_name::text <> all(app_cols)
    loop
      execute format('alter table public.%I alter column %I drop not null', t.tbl, c.column_name);
      raise notice 'Relaxed NOT NULL on %.%', t.tbl, c.column_name;
    end loop;

    -- 2. Drop stale CHECK constraints that reference leftover columns
    --    (e.g. an old properties.status check that no longer matches
    --    anything the app sends).
    for c in
      select con.conname, pg_get_constraintdef(con.oid) as def
      from pg_constraint con
      join pg_class rel on rel.oid = con.conrelid
      join pg_namespace ns on ns.oid = rel.relnamespace
      where ns.nspname = 'public'
        and rel.relname = t.tbl
        and con.contype = 'c'
    loop
      if exists (
        select 1
        from information_schema.columns col
        where col.table_schema = 'public'
          and col.table_name   = t.tbl
          and col.column_name::text <> all(app_cols)
          and c.def ilike '%' || col.column_name::text || '%'
      ) then
        execute format('alter table public.%I drop constraint %I', t.tbl, c.conname);
        raise notice 'Dropped stale check constraint % on %', c.conname, t.tbl;
      end if;
    end loop;
  end loop;
end $$;

-- ---------------------------------------------------------
-- Normalize legacy values BEFORE re-adding the value checks.
--
-- Older installs contain rows the current app can't produce —
-- most commonly tasks.linked_type = 'lead' from the removed Leads
-- feature. Adding a CHECK constraint on top of those rows fails with
-- "check constraint ... is violated by some row". These updates
-- rewrite only the out-of-range values; every other field is untouched.
-- ---------------------------------------------------------

-- Links to anything the app can't produce (e.g. old 'lead' links) are
-- unlinked. The task itself, its title, notes and assignees are kept.
-- 2026-09-12: 'project' joined 'property' as a valid link target. Re-running
-- an older copy of this file against a current database WOULD WIPE every
-- task-to-project link, so keep this list and the CHECK constraint below in
-- step with each other.
update tasks
   set linked_type = null,
       linked_id   = null
 where linked_type is not null
   and linked_type not in ('property','project');

-- A link type of 'property' pointing at a row that no longer exists
-- would render as a broken link — clear those too.
update tasks
   set linked_type = null,
       linked_id   = null
 where linked_type = 'property'
   and (linked_id is null or not exists (select 1 from properties p where p.id = tasks.linked_id));

-- Same for a project link whose project has been deleted.
update tasks
   set linked_type = null,
       linked_id   = null
 where linked_type = 'project'
   and (linked_id is null or not exists (select 1 from projects pr where pr.id = tasks.linked_id));

-- Orphan linked_id with no linked_type is meaningless to the app.
update tasks set linked_id = null where linked_type is null and linked_id is not null;

update tasks    set priority = 'medium' where priority is null or priority not in ('high','medium','low');
update tasks    set status   = 'todo'   where status   is null or status   not in ('todo','in-progress','done','blocked');
update projects set status   = 'ideas'  where status   is null or status   not in ('ideas','planned','in-progress','done');
update projects set priority = 'medium' where priority is null or priority not in ('high','medium','low');
update properties set status = 'pre-closing' where status is null or status not in ('pre-closing','closed','listed');

-- completed_at only means something on a done task, and the app expects
-- a done task to have one (its on-time / cycle-time stats read it).
update tasks set completed_at = null       where status <> 'done' and completed_at is not null;
update tasks set completed_at = current_date where status =  'done' and completed_at is null;

-- Re-assert the value checks the app DOES rely on. Dropped first so
-- re-running never errors on a duplicate constraint name.
alter table tasks    drop constraint if exists tasks_priority_check;
alter table tasks    drop constraint if exists tasks_status_check;
alter table tasks    drop constraint if exists tasks_linked_type_check;
alter table projects drop constraint if exists projects_status_check;
alter table projects drop constraint if exists projects_priority_check;
alter table properties drop constraint if exists properties_status_check;

-- Added one at a time and guarded: if a row still somehow violates one,
-- you get a NOTICE naming the constraint instead of the whole script
-- aborting, and the remaining fixes still apply.
do $$
declare
  c record;
begin
  for c in
    select * from (values
      ('tasks',    'tasks_priority_check',    $q$check (priority in ('high','medium','low'))$q$),
      ('tasks',    'tasks_status_check',      $q$check (status in ('todo','in-progress','done','blocked'))$q$),
      ('tasks',    'tasks_linked_type_check', $q$check (linked_type in ('property','project') or linked_type is null)$q$),
      ('projects', 'projects_status_check',   $q$check (status in ('ideas','planned','in-progress','done'))$q$),
      ('projects', 'projects_priority_check', $q$check (priority in ('high','medium','low'))$q$),
      ('properties', 'properties_status_check', $q$check (status in ('pre-closing','closed','listed','sold'))$q$)
    ) as v(tbl, cname, cdef)
  loop
    begin
      execute format('alter table public.%I add constraint %I %s', c.tbl, c.cname, c.cdef);
    exception when others then
      raise notice 'Skipped % — existing rows still violate it (%). Data is intact; the app will work, but review those rows.', c.cname, sqlerrm;
    end;
  end loop;
end $$;

-- Row Level Security: see auth-lockdown.sql (kept identical below).
-- =========================================================
-- Sign-in & access control (2026-09-23)
-- =========================================================
-- Every table is readable and writable ONLY by a signed-in login that is
-- linked to an ACTIVE row in public.users. The anon key on its own gets
-- nothing. Admins (users.app_role = 'admin') additionally manage the users
-- table; logins themselves are created by the admin-users Edge Function.
--
-- FRESH PROJECT: after running this, nobody can see anything until the first
-- admin is linked by hand. Create their login in Supabase -> Authentication
-- -> Users -> Add user, then:
--   update public.users set auth_id = '<auth user id>', email = '<email>',
--          app_role = 'admin', active = true where name = '<their name>';
-- =========================================================

alter table public.users add column if not exists auth_id uuid unique references auth.users(id) on delete set null;
alter table public.users add column if not exists email text;
alter table public.users add column if not exists app_role text not null default 'member';
alter table public.users add column if not exists active boolean not null default true;
alter table public.users drop constraint if exists users_app_role_check;
alter table public.users add constraint users_app_role_check check (app_role in ('admin','member'));

-- SECURITY DEFINER so policies on public.users can call them without recursing.
create or replace function public.current_member_id() returns uuid
language sql stable security definer set search_path = public as $$
  select id from public.users where auth_id = auth.uid() and active limit 1
$$;
create or replace function public.is_member() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.users where auth_id = auth.uid() and active)
$$;
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.users where auth_id = auth.uid() and active and app_role = 'admin')
$$;
revoke execute on function public.current_member_id(), public.is_member(), public.is_admin() from public, anon;
grant execute on function public.current_member_id(), public.is_member(), public.is_admin() to authenticated, service_role;

-- Workspace tables: any active teammate, full read/write.
do $$
declare
  tbl text;
begin
  foreach tbl in array array[
    'properties','tasks','projects',
    'kpi_metrics','kpi_meta','kpi_entries','kpi_targets','call_logs','campaign_logs',
    'funding_templates','audit_standards','audit_logs',
    'activity_entries','call_sessions','campaign_sends','dept_log_entries'
  ]
  loop
    execute format('alter table public.%I enable row level security', tbl);
    execute format('drop policy if exists "anon full access %s" on public.%I', tbl, tbl);
    execute format('drop policy if exists "members full access %s" on public.%I', tbl, tbl);
    execute format(
      'create policy "members full access %s" on public.%I for all to authenticated using (public.is_member()) with check (public.is_member())',
      tbl, tbl);
    execute format('revoke all on public.%I from anon', tbl);
    execute format('grant select, insert, update, delete on public.%I to authenticated', tbl);
  end loop;
end $$;

-- users: every teammate can see the team; only admins change it.
alter table public.users enable row level security;
drop policy if exists "anon full access users" on public.users;
drop policy if exists "members read users" on public.users;
drop policy if exists "admins write users" on public.users;
create policy "members read users" on public.users for select to authenticated using (public.is_member());
create policy "admins write users" on public.users for all to authenticated using (public.is_admin()) with check (public.is_admin());
revoke all on public.users from anon;
grant select, insert, update, delete on public.users to authenticated;

-- user_prefs: your own row (admins: any, for Reset all data).
alter table public.user_prefs enable row level security;
drop policy if exists "anon full access user_prefs" on public.user_prefs;
drop policy if exists "own prefs" on public.user_prefs;
create policy "own prefs" on public.user_prefs for all to authenticated
  using (user_id = public.current_member_id() or public.is_admin())
  with check (user_id = public.current_member_id() or public.is_admin());
revoke all on public.user_prefs from anon;
grant select, insert, update, delete on public.user_prefs to authenticated;

-- push_subscriptions: a device can only be registered to the person signed in on it.
alter table public.push_subscriptions enable row level security;
drop policy if exists "anon full access push_subscriptions" on public.push_subscriptions;
drop policy if exists "members own push" on public.push_subscriptions;
create policy "members own push" on public.push_subscriptions for all to authenticated
  using (public.is_member())
  with check (public.is_member() and user_id = public.current_member_id());
revoke all on public.push_subscriptions from anon;
grant select, insert, update, delete on public.push_subscriptions to authenticated;

-- Report functions (SECURITY DEFINER, so they bypass RLS): no longer callable
-- with just the anon key. The Edge Functions use the service role and are unaffected.
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname in (
      'avg_touches_before_deal','avg_touches_before_lost','cohort_from_contacted','cohort_lead_conversion',
      'purchase_stage_avgs','increment_kpi_entry','set_kpi_entry','refresh_ghl_kpis','refresh_sc_process_kpis',
      'queue_due_notifications','crm_today')
  loop
    execute format('revoke execute on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated, service_role', f.sig);
  end loop;
end $$;

-- =========================================================
-- Verify — run this after the script and confirm you see
-- completed_at on tasks, and no unexpected "NO" in is_nullable.
-- =========================================================
-- select table_name, column_name, data_type, is_nullable
-- from information_schema.columns
-- where table_schema='public'
--   and table_name in ('users','properties','tasks','projects',
--                      'kpi_metrics','kpi_meta','kpi_entries','kpi_targets','call_logs','campaign_logs',
--                      'user_prefs')
-- order by table_name, ordinal_position;

-- =========================================================
-- Done. Now:
--   1. Copy config.example.js -> config.js
--   2. Fill in your project URL and anon key
--   3. Hard-refresh index.html — the badge should read "Supabase"
-- =========================================================

-- ============================================================================
-- CRE Debt Tracker (2026-10-21)
--   market_rates     daily index readings, filled by the rates-sync Edge
--                    Function (Treasury.gov 5Y/10Y, NY Fed SOFR, prime =
--                    fed funds target upper + 3%). Read-only to the app.
--   cre_loan_quotes  lender quotes: index + spread (or flat fixed), terms.
-- ============================================================================
create table if not exists public.market_rates (
  series    text not null,            -- dgs5 | dgs10 | sofr | prime
  rate_date date not null,
  value     numeric not null,         -- percent, e.g. 4.25
  primary key (series, rate_date)
);
create index if not exists market_rates_date_idx on public.market_rates (rate_date desc);
alter table public.market_rates enable row level security;
drop policy if exists "members read market_rates" on public.market_rates;
create policy "members read market_rates" on public.market_rates
  for select to authenticated using (public.is_member());

create table if not exists public.cre_loan_quotes (
  id           uuid primary key default gen_random_uuid(),
  deal_name    text,
  lender       text not null,
  loan_type    text,
  rate_type    text not null default 'floating' check (rate_type in ('floating','fixed')),
  index_key    text check (index_key in ('dgs5','dgs10','sofr','prime')),
  spread_bps   numeric,
  floor_rate   numeric,
  fixed_rate   numeric,
  loan_amount  numeric,
  ltv          numeric,
  term_months  int,
  amort_years  numeric,
  io_months    int,
  orig_fee_pct numeric,
  prepay       text,
  quote_date   date default current_date,
  status       text default 'quoted',
  notes        text,
  user_id      uuid,
  created_at   timestamptz default now()
);
alter table public.cre_loan_quotes enable row level security;
drop policy if exists "members full access cre_loan_quotes" on public.cre_loan_quotes;
create policy "members full access cre_loan_quotes" on public.cre_loan_quotes
  for all to authenticated using (public.is_member()) with check (public.is_member());

-- Shared secret the cron job sends to rates-sync:
--   insert into public.app_secrets(key, value) values ('RATES_SECRET', encode(gen_random_bytes(24),'hex'))
--   on conflict (key) do nothing;
-- Weekday schedule (13:15 and 22:15 UTC, after SOFR and Treasury publish):
--   select cron.schedule('rates-sync-daily', '15 13,22 * * 1-5', $$select net.http_post(
--     url := 'https://yahosblylysopbxgztvg.supabase.co/functions/v1/rates-sync',
--     headers := jsonb_build_object('Content-Type','application/json','x-rates-secret',
--       (select value from public.app_secrets where key='RATES_SECRET')),
--     timeout_milliseconds := 120000)$$);

-- ============================================================================
-- Markets tab (2026-10-27)
--   market_states    states we model in, in display order
--   market_counties  per county: flip / subdivide yes-no, notes, and
--                    Landportal MLS land stats (sold last 12 months, active
--                    listings now). County names come from the app's
--                    embedded Census list; rows exist only once touched.
-- ============================================================================
create table if not exists public.market_states (
  state_fp text primary key,          -- 2-digit state FIPS, e.g. '47'
  sort     int default 0,
  added_at timestamptz default now()
);
create table if not exists public.market_counties (
  fips            text primary key,   -- 5-digit county FIPS
  state_fp        text not null,
  flip            text check (flip in ('yes','no')),
  subdivide       text check (subdivide in ('yes','no')),
  notes           text,
  sold_12m        int,
  active_listings int,
  stats_at        timestamptz,
  updated_at      timestamptz default now()
);
create index if not exists market_counties_state_idx on public.market_counties (state_fp);
alter table public.market_states enable row level security;
alter table public.market_counties enable row level security;
drop policy if exists "members full access market_states" on public.market_states;
create policy "members full access market_states" on public.market_states
  for all to authenticated using (public.is_member()) with check (public.is_member());
drop policy if exists "members full access market_counties" on public.market_counties;
create policy "members full access market_counties" on public.market_counties
  for all to authenticated using (public.is_member()) with check (public.is_member());

-- Markets v2 (2026-10-27): 1 / 6 / 12 month windows and acreage bins,
-- written by the market-refresh Edge Function. bins = {e: edges,
-- a / s1 / s6 / s12: counts per acreage bin, u: counts with no lot size}.
alter table public.market_counties add column if not exists sold_1m int;
alter table public.market_counties add column if not exists sold_6m int;
alter table public.market_counties add column if not exists bins jsonb;
-- Days on market, entered by hand (Landportal's API doesn't expose it).
alter table public.market_counties add column if not exists dom_days int;
-- Landportal credentials for market-refresh (server-side only):
--   insert into public.app_secrets(key, value) values
--     ('LANDPORTAL_API_URL', 'https://...'), ('LANDPORTAL_API_TOKEN', '...')
--   on conflict (key) do update set value = excluded.value;
-- Price per acre by lot size, pulled on request per county (market-refresh ppaOnly).
-- ppa = {e: $/acre band edges, s1/s6/s12: [acreage bin][band] sale counts}.
alter table public.market_counties add column if not exists ppa jsonb;
alter table public.market_counties add column if not exists ppa_at timestamptz;
-- Compact median $/acre per size bucket per window, for row thumbnails.
alter table public.market_counties add column if not exists ppa_sum jsonb;

-- Markets: separate flip and subdivide notes per county
alter table public.market_counties add column if not exists notes_flip text;
alter table public.market_counties add column if not exists notes_sub text;

-- Properties: Under contract stage (2026-11-01)
alter table public.properties add column if not exists under_contract_date date;
alter table public.properties drop constraint if exists properties_status_check;
alter table public.properties add constraint properties_status_check check (status = any (array['pre-closing','closed','listed','under-contract','sold']));

-- Google Calendar: one connection per login, readable only by the gcal Edge Function (2026-11-01)
create table if not exists public.gcal_connections (
  auth_id uuid primary key references auth.users(id) on delete cascade,
  google_email text,
  refresh_token text not null,
  access_token text,
  access_expires_at timestamptz,
  connected_at timestamptz not null default now()
);
alter table public.gcal_connections enable row level security;
revoke all on public.gcal_connections from anon, authenticated;

-- Tasks: who created each task (2026-11-03). Stamped by the database on insert
-- from the signed-in login, so it can't be faked from the page; updates never change it.
alter table public.tasks add column if not exists created_by uuid references public.users(id) on delete set null;
create or replace function public.tasks_set_created_by() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.created_by := (select id from public.users where auth_id = auth.uid() limit 1);
  return new;
end $$;
drop trigger if exists tasks_set_created_by on public.tasks;
create trigger tasks_set_created_by before insert on public.tasks
  for each row execute function public.tasks_set_created_by();
create or replace function public.tasks_keep_created_by() returns trigger
language plpgsql as $$
begin
  new.created_by := old.created_by;
  return new;
end $$;
drop trigger if exists tasks_keep_created_by on public.tasks;
create trigger tasks_keep_created_by before update on public.tasks
  for each row execute function public.tasks_keep_created_by();

-- CRM tasks -> Google Calendar (2026-11-03): no schema change. Events are tagged with
-- extendedProperties.private.crmTaskId and found again by that tag; the CRM calls the gcal
-- function (action task_changed) after every task save or delete.

-- Per-person tab access (2026-11-09). null = every tab, otherwise a JSON list of tab ids.
alter table public.users add column if not exists tab_access jsonb;
-- Only admins (or server code) may change tab access, admin role, active status or login link.
create or replace function public.users_guard_access() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(auth.role(), '') = 'service_role' or public.is_admin() then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.app_role := 'member';
    new.tab_access := null;
    return new;
  end if;
  new.tab_access := old.tab_access;
  new.app_role := old.app_role;
  new.active := old.active;
  new.auth_id := old.auth_id;
  return new;
end $$;
drop trigger if exists users_guard_access on public.users;
create trigger users_guard_access before insert or update on public.users
  for each row execute function public.users_guard_access();

-- Properties: Redfin listing link + double close flag (2026-11-18).
-- redfin_url counts as a listing link (moves the deal to Listed), alongside listing_url / listing_url_2.
-- double_close = we hold the contract and market it, closing on the purchase right before the sale.
-- The app shows these deals in the Closed tab labelled "Double close"; status is still written as 'closed'.
alter table public.properties add column if not exists redfin_url text;
alter table public.properties add column if not exists double_close boolean not null default false;

-- Google Calendar: which of their own calendars each person shows on the dashboard (2026-11-15).
-- null = default (only their primary calendar). Private like the rest of gcal_connections.
alter table public.gcal_connections add column if not exists shown_calendars text[];

-- Properties: closing costs on both sides so equity is net (2026-11-18).
-- Equity = sell price - buy price - buy closing costs - sell closing costs.
-- null = never entered (the app flags these in red); 0 = entered, none.
alter table public.properties add column if not exists buy_closing_costs numeric;
alter table public.properties add column if not exists sell_closing_costs numeric;

-- Properties: agent commission as % of sale price, subtracted from equity (2026-11-19).
-- null = never entered (flagged in red in the app); 0 = entered, none.
alter table public.properties add column if not exists commission_pct numeric;

-- Properties: subdivide projects with child parcels (2026-11-22).
-- child_parcels holds each lot: name, acres, ask/sold price, Zillow/Redfin links, views/saves log.
alter table public.properties add column if not exists is_subdivide boolean not null default false;
alter table public.properties add column if not exists child_parcels jsonb not null default '[]'::jsonb;

-- Properties: recently deleted (2026-11-22). Deleting sets deleted_at; the app hides these rows,
-- offers Restore for 7 days, then removes them for good on the next load.
alter table public.properties add column if not exists deleted_at timestamptz;

-- Properties: purchase contract dates for double closes (2026-12-15).
-- purchase_contract_end = last day we can close with the seller, so the property has to sell by then.
alter table public.properties add column if not exists purchase_contract_date date;
alter table public.properties add column if not exists purchase_contract_end date;
