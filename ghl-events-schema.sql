-- =========================================================
-- Utopian CRM — GHL event log + KPI rollup
--
-- SAFE TO RE-RUN. Additive and idempotent, same as schema.sql.
-- Run this once in the Supabase SQL Editor before deploying the
-- ghl-webhook Edge Function.
--
-- DESIGN
--   ghl_events is an append-only raw log of every webhook GHL sends
--   us — one row per event, nothing interpreted at write time. The
--   Edge Function's only job is "did this arrive, save it." All the
--   KPI logic (which stage means what, how hours get computed, which
--   events count as "contacted") lives here in SQL instead, in
--   refresh_ghl_kpis(). That split matters: if a mapping turns out to
--   be wrong, or GHL adds a field, we fix the SQL and re-run it
--   against history we already have — we don't lose data because the
--   ingestion function guessed wrong on day one.
--
--   Locked before this were written into the two functions below, matching
--   what was actually agreed on:
--     leadsProduced      — new opportunities in "Lead --> Contract" that day
--     hotLeadsProduced   — first-ever entry into "Priority Offer Ready", locked permanently
--     leadsOfferedOn     — entries into "Send Paperwork" (counts every entry,
--                          see note above the view — this is the one place a
--                          different reading was possible and wasn't fully pinned down)
--     contractsSent /
--     contractSentHrs    — contact_status custom field flips to "Sent"
--     contractsClosed /
--     dealsProduced      — first-ever entry into "Deal Closed!" in
--                          "Lead --> Contract" specifically, locked permanently
--     firstContactHrs /
--     firstContactCount  — opportunity createdAt -> first outbound call/SMS to
--                          that lead's contact. Stored as a daily SUM of hours
--                          plus the count it covers, so the dashboard divides
--                          once across the whole range.
--     touchPoints        — count of message/call events that day
--     leadsContacted     — call >15s AND Lead Notes non-empty, OR inbound SMS
--                          reply; locked on the day the later of the two
--                          conditions is first satisfied
--     offersPrepared /
--     offerPrepHrs       — a lead exiting "Vetted Lead" into any other
--                          stage. Count = number of exits that day.
--                          Hours = time between entering and leaving
--                          Vetted Lead, averaged over that day's exits.
--
--   NOT included yet, still open:
--     Everything in the Due Diligence + Funding group — not scoped yet.
--
--   INGESTION METHOD: hourly poll, not webhooks. ghl-hourly-poll calls
--   GHL's API directly once an hour, compares what it sees against
--   ghl_opportunity_state / ghl_contact_state / ghl_conversation_state
--   (this file, below) to find what changed since the last check, and
--   writes synthetic rows into ghl_events in the exact same shape a
--   webhook would have produced — occurred_at is GHL's own timestamp
--   (lastStageChangeAt, dateAdded, etc.), not poll time, so hour
--   precision is preserved even though we only check once an hour.
--   refresh_ghl_kpis() below doesn't know or care which one produced
--   its input rows. (A ghl-webhook function also exists in this repo
--   from an earlier design — it still works if you'd rather use real
--   GHL webhooks, but it's not required; the polling function is
--   self-contained and needs no GHL-side webhook/workflow setup at all.)
--
--   HONEST CAVEAT: the shape of a contact's customFields array
--   (specifically, whether each entry uses "id"/"value" keys) is
--   assumed from GHL's field-definitions endpoint, not confirmed
--   against a live populated example — the one contact we probed
--   earlier had an empty customFields array. First real poll run
--   needs a quick look (select raw from ghl_events where event_type =
--   'ContactUpdate' limit 5) to confirm this matches; if not, the
--   jsonb_array_elements(...) lookups in this file need adjusting.
-- =========================================================

-- ---------------------------------------------------------
-- Pipeline / stage IDs, from the live GHL account (see ghl-probe.py
-- output). Hardcoded here rather than looked up at query time — these
-- don't change without someone editing the pipeline in GHL, and
-- hardcoding means the SQL is readable without cross-referencing IDs.
-- If a stage ever gets renamed or rebuilt in GHL, these need updating.
-- ---------------------------------------------------------
--   pipeline "Lead --> Contract"          9wvdoIQrdKYrmeAnfod6
--     "Vetted Lead"                       094c7357-ee4a-4f88-b3b3-01e7ad6e8b17
--     "Priority Offer Ready"              eaf42c26-3d83-4bc1-bf20-f4974f0bf741
--     "Send Paperwork"                    6bcfc8b4-2037-453a-9279-2e38da9c63ad
--     "Deal Closed!"                      462724b5-24ce-4a16-b198-ba5c290eab85
--   custom field "Contract Status"        SsD1lNNGo0UKFQG0K4Ti  (contact.contract_status)
--   custom field "Lead Notes"             u19ve7mWJJUctzbrAqZ7  (contact.previous_sale_attempts__history)

-- ---------------------------------------------------------
-- ghl_events — append-only raw log
-- ---------------------------------------------------------
create table if not exists ghl_events (
  id            uuid primary key default gen_random_uuid(),
  event_type    text not null,        -- e.g. 'OpportunityStageUpdate', 'ContactUpdate', 'InboundMessage'
  occurred_at   timestamptz not null, -- from the payload (dateAdded / dateUpdated), not receipt time
  received_at   timestamptz not null default now(),
  contact_id    text,
  opportunity_id text,
  pipeline_id   text,
  stage_id      text,
  message_type  text,                 -- 'TYPE_CALL', 'TYPE_SMS', etc., when present
  direction     text,                 -- 'inbound' / 'outbound', when present
  call_duration_secs integer,         -- meta.call.duration, when present
  raw           jsonb not null        -- the full payload, always. Nothing is ever lost
                                       -- to a field we didn't think to pull out above.
);
alter table ghl_events add column if not exists event_type    text;
alter table ghl_events add column if not exists occurred_at   timestamptz;
alter table ghl_events add column if not exists received_at   timestamptz not null default now();
alter table ghl_events add column if not exists contact_id    text;
alter table ghl_events add column if not exists opportunity_id text;
alter table ghl_events add column if not exists pipeline_id   text;
alter table ghl_events add column if not exists stage_id      text;
alter table ghl_events add column if not exists message_type  text;
alter table ghl_events add column if not exists direction     text;
alter table ghl_events add column if not exists call_duration_secs integer;
alter table ghl_events add column if not exists raw           jsonb;

create index if not exists idx_ghl_events_type       on ghl_events(event_type);
create index if not exists idx_ghl_events_occurred    on ghl_events(occurred_at);
create index if not exists idx_ghl_events_contact     on ghl_events(contact_id);
create index if not exists idx_ghl_events_opportunity on ghl_events(opportunity_id);

-- Locked-down: only the service role (the Edge Function, using
-- SUPABASE_SERVICE_ROLE_KEY) can read or write this table. The anon
-- key — the one that's public in config.js — gets nothing. The
-- dashboard never queries this table directly; it only ever reads
-- kpi_entries, which holds aggregate counts, not raw event data.
alter table ghl_events enable row level security;
drop policy if exists "service role only" on ghl_events;
create policy "service role only" on ghl_events for all to service_role using (true) with check (true);
revoke all on ghl_events from anon, authenticated;
grant all on ghl_events to service_role;

-- Two events for the same GHL record can arrive out of order or get
-- retried by GHL's webhook sender. This table is intentionally NOT
-- deduplicated on receipt — every delivery gets a row. The rollup
-- function below is what makes "counted once, permanently" true,
-- not the ingestion layer. That's a deliberate simplification: making
-- ingestion dumb and idempotent-by-being-additive means a webhook
-- retry can never cause data loss, only a harmless duplicate row.

-- ---------------------------------------------------------
-- ghl_locked_events — the "counted once, permanently" ledger
--
-- For hotLeadsProduced, contractsClosed/dealsProduced, and
-- leadsContacted: once we've counted a given (metric, entity) as
-- having happened, that day is locked forever, even if the
-- underlying GHL record moves again later (leaves the stage,
-- reopens, etc.). This table is that lock. refresh_ghl_kpis()
-- checks it before inserting a new lock, so re-running the rollup
-- is always safe and never re-attributes a day.
-- ---------------------------------------------------------
create table if not exists ghl_locked_events (
  id          uuid primary key default gen_random_uuid(),
  metric_key  text not null,     -- 'hotLeadsProduced', 'dealsProduced', 'leadsContacted'
  entity_id   text not null,     -- opportunity_id or contact_id, depending on the metric
  log_date    date not null,
  created_at  timestamptz not null default now()
);
alter table ghl_locked_events add column if not exists metric_key text;
alter table ghl_locked_events add column if not exists entity_id  text;
alter table ghl_locked_events add column if not exists log_date   date;
alter table ghl_locked_events add column if not exists created_at timestamptz not null default now();

do $$
begin
  create unique index if not exists uq_ghl_locked_events on ghl_locked_events(metric_key, entity_id);
exception when others then
  raise notice 'Could not make ghl_locked_events(metric_key, entity_id) unique (duplicates?): %', sqlerrm;
end $$;

alter table ghl_locked_events enable row level security;
drop policy if exists "service role only" on ghl_locked_events;
create policy "service role only" on ghl_locked_events for all to service_role using (true) with check (true);
revoke all on ghl_locked_events from anon, authenticated;
grant all on ghl_locked_events to service_role;

-- ---------------------------------------------------------
-- Poll state tables — "what we last saw," one row per GHL record.
-- The hourly poll diffs the API's current answer against these to
-- figure out what's new since the last check. Without these, every
-- poll would look like every opportunity/contact changed, every time.
-- ---------------------------------------------------------
create table if not exists ghl_opportunity_state (
  opportunity_id text primary key,
  pipeline_id    text,
  stage_id       text,
  last_stage_change_at timestamptz,
  contact_id     text,
  updated_at     timestamptz not null default now()
);
alter table ghl_opportunity_state enable row level security;
drop policy if exists "service role only" on ghl_opportunity_state;
create policy "service role only" on ghl_opportunity_state for all to service_role using (true) with check (true);
revoke all on ghl_opportunity_state from anon, authenticated;
grant all on ghl_opportunity_state to service_role;

create table if not exists ghl_contact_state (
  contact_id     text primary key,
  contract_status_sent boolean not null default false,
  lead_notes_nonempty  boolean not null default false,
  last_seen_updated_at timestamptz,
  -- ADDED 2026-08-16, for the free (no Zapier Code/Webhooks) Smarter
  -- Contact processing-time pipeline. contact_date_added is the contact's
  -- own GHL creation timestamp (when the SC->GHL zap actually created the
  -- record); sms_reply_at_raw is the raw comma-joined "Message History
  -- Date" list, passed straight through by that same zap into a GHL
  -- custom field (SMS Reply At, id u6uszYSPjmajNbSS2NbF) with zero
  -- computation on Zapier's side. refresh_sc_process_kpis() below does
  -- all the parsing/math in SQL. See that function and
  -- supabase/functions/ghl-hourly-poll/index.ts (pollContacts) for how
  -- these get populated.
  contact_date_added timestamptz,
  sms_reply_at_raw text,
  -- ADDED 2026-08-28: the GHL contact's "Zillow Listing" custom field
  -- (Closing and Marketing section). Stored so pollContacts can tell when
  -- it CHANGES and only then push the new value into properties.listing_url
  -- -- matched by properties.property_id = ghl_contact_state.contact_id,
  -- since the property's own Property ID field is set to the same value as
  -- the GHL contact id that produced it. See
  -- supabase/functions/ghl-hourly-poll/index.ts (zillowListingUrl /
  -- FIELD_ZILLOW_LISTING / the sync step at the end of pollContacts).
  zillow_listing_url text,
  updated_at     timestamptz not null default now()
);
alter table ghl_contact_state add column if not exists zillow_listing_url text;
alter table ghl_contact_state enable row level security;
drop policy if exists "service role only" on ghl_contact_state;
create policy "service role only" on ghl_contact_state for all to service_role using (true) with check (true);
revoke all on ghl_contact_state from anon, authenticated;
grant all on ghl_contact_state to service_role;

create table if not exists ghl_conversation_state (
  conversation_id text primary key,
  last_message_id text,
  last_message_at timestamptz,
  updated_at      timestamptz not null default now()
);
alter table ghl_conversation_state enable row level security;
drop policy if exists "service role only" on ghl_conversation_state;
create policy "service role only" on ghl_conversation_state for all to service_role using (true) with check (true);
revoke all on ghl_conversation_state from anon, authenticated;
grant all on ghl_conversation_state to service_role;

-- ---------------------------------------------------------
-- increment_kpi_entry — additive upsert, shared with lead-entry-lag
--
-- lead-entry-lag (the other session's Edge Function, for Smarter
-- Contact) already calls an RPC with this name. Defining it here too,
-- guarded so it doesn't clobber an existing version — if that
-- function already created this exact signature, this is a no-op.
-- ---------------------------------------------------------
create or replace function increment_kpi_entry(p_metric_key text, p_log_date date, p_value numeric)
returns void
language plpgsql
security definer
as $$
begin
  insert into kpi_entries (metric_key, log_date, value)
  values (p_metric_key, p_log_date, p_value)
  on conflict (metric_key, log_date)
  do update set value = kpi_entries.value + excluded.value;
end;
$$;

-- Overwrite upsert — for metrics where each rollup run should REPLACE
-- the day's value rather than add to it (used for the *Hrs averages,
-- since re-running the rollup should recompute the average, not
-- inflate it every time the job fires).
create or replace function set_kpi_entry(p_metric_key text, p_log_date date, p_value numeric)
returns void
language plpgsql
security definer
as $$
begin
  insert into kpi_entries (metric_key, log_date, value)
  values (p_metric_key, p_log_date, p_value)
  on conflict (metric_key, log_date)
  do update set value = excluded.value;
end;
$$;

-- ---------------------------------------------------------
-- refresh_ghl_kpis(target_date) — the actual KPI logic
--
-- Call this once a day (see the rollup Edge Function) for "yesterday".
-- Safe to re-run for any date, any number of times — locked events
-- stay locked, and the *Hrs metrics use set_kpi_entry so they get
-- recomputed cleanly rather than double-counted.
-- ---------------------------------------------------------
create or replace function refresh_ghl_kpis(target_date date)
returns void
language plpgsql
security definer
as $$
declare
  PIPE_LEAD_TO_CONTRACT constant text := '9wvdoIQrdKYrmeAnfod6';
  STAGE_VETTED_LEAD     constant text := '094c7357-ee4a-4f88-b3b3-01e7ad6e8b17';
  STAGE_PRIORITY_OFFER  constant text := 'eaf42c26-3d83-4bc1-bf20-f4974f0bf741';
  -- RE-MAPPED 2026-08-18. '6bcfc8b4...' was the original "Send Paperwork" id,
  -- hardcoded when this file was written. The pipeline has since been rebuilt
  -- in GHL: that id has seen 2 stage events, ever, last one 2026-08-11, while
  -- 7 stage ids carrying most of the traffic aren't in this list at all.
  -- Anything keyed to the old id silently reported ~0 forever.
  --
  -- STAGE_PAPERWORK below is identified from event data, not from GHL's API
  -- (webhook/poll payloads don't carry stage names). Three signals agree:
  --   1. Both contacts ever marked Contract Status = "Sent" sat in this stage
  --      immediately before that flip (36 hrs and 118 hrs prior).
  --   2. It is the only stage ever observed immediately preceding Deal Closed!
  --   3. It sits late in the funnel: Vetted Lead -> 03fee1af -> here -> closed.
  -- If GHL ever says otherwise, correct THIS ONE LINE -- both leadsOfferedOn
  -- and the contractSentHrs clock read from it.
  STAGE_PAPERWORK       constant text := 'c9c5aa45-fdd3-47f6-9da9-e0d59f59defe';
  STAGE_SEND_PAPERWORK  constant text := '6bcfc8b4-2037-453a-9279-2e38da9c63ad';  -- legacy, dead since the rebuild
  STAGE_DEAL_CLOSED     constant text := '462724b5-24ce-4a16-b198-ba5c290eab85';
  STAGE_NOT_A_FIT       constant text := 'af524f69-fb50-4776-a0ee-d93639eb379e';
  FIELD_CONTRACT_STATUS constant text := 'SsD1lNNGo0UKFQG0K4Ti';
  FIELD_LEAD_NOTES      constant text := 'u19ve7mWJJUctzbrAqZ7';
  -- CENTRAL DAYS, not UTC (2026-08-26). The database runs in UTC, so
  -- `target_date::timestamptz` meant midnight UTC — a "day" ran 7pm to 7pm
  -- Central. 5.8% of all calls and texts (97 of 1,669) were filed against the
  -- wrong day: anything after 7pm Central counted as tomorrow. Harmless in a
  -- 30-day total, glaring the moment anyone filters to a single day, which
  -- the dashboard and KPI page now both allow.
  --
  -- `at time zone 'America/Chicago'` reads the local wall-clock midnight and
  -- returns the correct absolute instant, and it is DST-aware — no hardcoded
  -- -5/-6 to break in March and November. Applied to every day-bucketing
  -- function in this file so they cannot disagree with each other.
  day_start timestamptz := (target_date::timestamp) at time zone 'America/Chicago';
  day_end   timestamptz := ((target_date + 1)::timestamp) at time zone 'America/Chicago';
  v_first_contact_hrs   numeric;
  v_first_contact_count integer;
  v_first_attempt_hrs   numeric;
  v_first_attempt_count integer;
  v_contract_sent_hrs   numeric;
  v_contract_sent_count integer;
begin

  -- leadsProduced: CHANGED 2026-08-15 (again). Now counts every opportunity
  -- CREATED in the Lead-->Contract pipeline, full stop — "every time a lead
  -- comes in and a contact is made" — not restricted to a specific stage
  -- (earlier versions narrowed this to "any stage" then to "Vetted Lead
  -- only"; both undercounted per an explicit correction). OpportunityCreate
  -- fires exactly once per opportunity by construction, so this is
  -- naturally a one-time count; still routed through the lock table (same
  -- idempotent pattern as the others below) purely as a safety net against
  -- duplicate event ingestion, not because dedup logic is doing real work
  -- here. (Also FIXED 2026-08-15, same day: earlier versions of this block
  -- counted directly from ghl_events while excluding already-locked
  -- opportunities, which is NOT idempotent — re-running refresh_ghl_kpis
  -- for an already-backfilled date found zero "new" opportunities and
  -- silently overwrote a correct historical value with 0. Lock first, then
  -- count rows already locked for that exact log_date — safe to re-run.)
  insert into ghl_locked_events (metric_key, entity_id, log_date)
  select 'leadsProduced', opportunity_id, target_date
  from ghl_events
  where event_type = 'OpportunityCreate'
    and pipeline_id = PIPE_LEAD_TO_CONTRACT
    and occurred_at >= day_start and occurred_at < day_end
    and opportunity_id not in (select entity_id from ghl_locked_events where metric_key = 'leadsProduced')
  on conflict (metric_key, entity_id) do nothing;

  perform set_kpi_entry('leadsProduced', target_date, (
    select count(*) from ghl_locked_events where metric_key = 'leadsProduced' and log_date = target_date
  ));

  -- hotLeadsProduced: first-ever entry into Priority Offer Ready, locked permanently.
  insert into ghl_locked_events (metric_key, entity_id, log_date)
  select 'hotLeadsProduced', opportunity_id, target_date
  from ghl_events
  where event_type = 'OpportunityStageUpdate'
    and stage_id = STAGE_PRIORITY_OFFER
    and occurred_at >= day_start and occurred_at < day_end
    and opportunity_id not in (select entity_id from ghl_locked_events where metric_key = 'hotLeadsProduced')
  on conflict (metric_key, entity_id) do nothing;
  perform set_kpi_entry('hotLeadsProduced', target_date, (
    select count(*) from ghl_locked_events where metric_key = 'hotLeadsProduced' and log_date = target_date
  ));

  -- leadsOfferedOn: RE-MAPPED 2026-08-18 to STAGE_PAPERWORK (see the constant
  -- above -- the old Send Paperwork id is dead, so this metric and the "% of
  -- leads offered on" tile that reads it were stuck near zero). Reaching
  -- Deal Closed! also qualifies: a lead cannot close without having been
  -- offered on, and dragging a card straight to closed shouldn't erase the
  -- offer. The legacy id stays in the list so the two opportunities that did
  -- pass through it historically still count.
  -- CHANGED 2026-08-15 -- now first-ever entry into Send
  -- Paperwork, locked permanently, same pattern as hotLeadsProduced /
  -- dealsProduced / offersPrepared. This was the one place the exact
  -- counting rule was left ambiguous when the rollup was first built;
  -- explicitly resolved now to "count once per opportunity." Re-entries no
  -- longer inflate the count. Still gated to opportunities already counted
  -- in leadsProduced (numerator ⊆ denominator, enforced 2026-08-15 earlier
  -- the same day).
  insert into ghl_locked_events (metric_key, entity_id, log_date)
  select 'leadsOfferedOn', opportunity_id, target_date
  from ghl_events
  where event_type = 'OpportunityStageUpdate'
    and pipeline_id = PIPE_LEAD_TO_CONTRACT
    and stage_id in (STAGE_PAPERWORK, STAGE_SEND_PAPERWORK, STAGE_DEAL_CLOSED)
    and occurred_at >= day_start and occurred_at < day_end
    and opportunity_id not in (select entity_id from ghl_locked_events where metric_key = 'leadsOfferedOn')
    and opportunity_id in (select entity_id from ghl_locked_events where metric_key = 'leadsProduced')
  on conflict (metric_key, entity_id) do nothing;
  perform set_kpi_entry('leadsOfferedOn', target_date, (
    select count(*) from ghl_locked_events where metric_key = 'leadsOfferedOn' and log_date = target_date
  ));

  -- contractsClosed / dealsProduced: first-ever entry into Deal Closed!
  -- in Lead-->Contract, locked permanently. Same underlying event feeds both metrics.
  -- FIXED 2026-08-15: added an explicit leadsProduced membership check
  -- (belt-and-suspenders alongside the existing pipeline_id filter) so a
  -- deal can never close and count without ever appearing in leadsProduced.
  insert into ghl_locked_events (metric_key, entity_id, log_date)
  select 'dealsProduced', opportunity_id, target_date
  from ghl_events
  where event_type = 'OpportunityStageUpdate'
    and pipeline_id = PIPE_LEAD_TO_CONTRACT
    and stage_id = STAGE_DEAL_CLOSED
    and occurred_at >= day_start and occurred_at < day_end
    and opportunity_id not in (select entity_id from ghl_locked_events where metric_key = 'dealsProduced')
    and opportunity_id in (select entity_id from ghl_locked_events where metric_key = 'leadsProduced')
  on conflict (metric_key, entity_id) do nothing;
  perform set_kpi_entry('dealsProduced', target_date, (
    select count(*) from ghl_locked_events where metric_key = 'dealsProduced' and log_date = target_date
  ));
  perform set_kpi_entry('contractsClosed', target_date, (
    select count(*) from ghl_locked_events where metric_key = 'dealsProduced' and log_date = target_date
  ));

  -- contractsSent / contractSentHrs: Contract Status custom field flips to "Sent".
  -- ContactUpdate payloads carry the full customFields array; we look for
  -- this specific field id holding "Sent" and compare against whether
  -- we've already logged this contact as sent before.
  -- FIXED 2026-08-15: ContactUpdate events carry contact_id, not
  -- opportunity_id, so this had no tie back to leadsProduced at all.
  -- Resolve the contact to its opportunity via that contact's
  -- OpportunityCreate event in Lead-->Contract, and require that
  -- opportunity to already be in the leadsProduced lock set.
  with sent_events as (
    select
      contact_id,
      occurred_at,
      raw
    from ghl_events
    where event_type = 'ContactUpdate'
      and occurred_at >= day_start and occurred_at < day_end
      and exists (
        select 1 from jsonb_array_elements(coalesce(raw->'customFields', '[]'::jsonb)) f
        where f->>'id' = FIELD_CONTRACT_STATUS
          and f->>'value' ilike '%sent%'
      )
      and contact_id not in (select entity_id from ghl_locked_events where metric_key = 'contractsSent')
      and contact_id in (
        select contact_id from ghl_events
        where event_type = 'OpportunityCreate'
          and pipeline_id = PIPE_LEAD_TO_CONTRACT
          and opportunity_id in (select entity_id from ghl_locked_events where metric_key = 'leadsProduced')
      )
  )
  insert into ghl_locked_events (metric_key, entity_id, log_date)
  select distinct on (contact_id) 'contractsSent', contact_id, target_date
  from sent_events
  order by contact_id, occurred_at asc
  on conflict (metric_key, entity_id) do nothing;

  perform set_kpi_entry('contractsSent', target_date, (
    select count(*) from ghl_locked_events where metric_key = 'contractsSent' and log_date = target_date
  ));

  -- contractSentHrs: for contracts locked today, hours from the
  -- opportunity's FIRST ENTRY into the "Send Paperwork" stage to the Sent
  -- event. CHANGED 2026-08-16 -- previously measured from the contact's
  -- earliest-ever ghl_events row (a proxy for GHL record creation), which
  -- overstated the real prep-to-send lag by including everything before
  -- the lead ever reached Send Paperwork (time in earlier stages, initial
  -- vetting, etc). The user's framing: "time from when the lead enters
  -- the pipeline stage send paperwork to contract sent marked." Contracts
  -- with no matching Send Paperwork entry (shouldn't normally happen, but
  -- data can be messy) are simply excluded via the inner join -- avg()
  -- already skips nulls, so this is the safe default.
  -- CHANGED 2026-08-18: stores a daily SUM of hours plus contractSentCount,
  -- instead of a pre-averaged value. The dashboard's 'avg' calc is
  -- sum(total)/sum(count) across the range, so a stored average was being
  -- divided a second time -- the same shape bug firstContactHrs had. The
  -- paired count is the contracts the sum actually covers, which is NOT the
  -- same as contractsSent: a contract whose lead never passed through the
  -- paperwork stage has no start timestamp and is excluded from both.
  select
    coalesce(sum(extract(epoch from (se.occurred_at - pw.entered_paperwork_at)) / 3600.0), 0),
    count(*)
  into v_contract_sent_hrs, v_contract_sent_count
  from ghl_locked_events le
  join lateral (
    select occurred_at from ghl_events
    where event_type = 'ContactUpdate' and contact_id = le.entity_id
      and exists (
        select 1 from jsonb_array_elements(coalesce(raw->'customFields','[]'::jsonb)) f
        where f->>'id' = FIELD_CONTRACT_STATUS and f->>'value' ilike '%sent%'
      )
    order by occurred_at asc limit 1
  ) se on true
  join lateral (
    select min(occurred_at) as entered_paperwork_at from ghl_events
    where contact_id = le.entity_id
      and event_type = 'OpportunityStageUpdate'
      and pipeline_id = PIPE_LEAD_TO_CONTRACT
      and stage_id in (STAGE_PAPERWORK, STAGE_SEND_PAPERWORK)
  ) pw on true
  where le.metric_key = 'contractsSent' and le.log_date = target_date
    and pw.entered_paperwork_at is not null
    and se.occurred_at >= pw.entered_paperwork_at;

  perform set_kpi_entry('contractSentHrs',   target_date, v_contract_sent_hrs);
  perform set_kpi_entry('contractSentCount', target_date, v_contract_sent_count);

  -- firstAttemptHrs/Count  — time to first ATTEMPT  (we dialled or texted)
  -- firstContactHrs/Count  — time to first REACH     (they actually engaged)
  --
  -- Both run off the same per-lead clock: the opportunity's OpportunityCreate
  -- timestamp. Each lead contributes exactly one number to each metric, the
  -- day that milestone landed, and never counts again. Stored as a daily SUM
  -- of hours plus the count it covers, so the dashboard divides once across
  -- whatever range is selected (see the 'avg' calc type in index.html).
  --
  -- The split, added 2026-08-18: "attempt" is any outbound call or SMS,
  -- however short, answered or not -- it measures OUR responsiveness, and is
  -- the only one of the two we fully control. "Reach" requires the lead to
  -- have actually engaged: an outbound call that lasted more than 15 seconds
  -- (someone picked up and talked) or any inbound message back from them. It
  -- measures how long the round trip really takes. Reach is necessarily >=
  -- attempt for any given lead, and fewer leads ever qualify, so the two
  -- numbers answer different questions and are shown side by side on one card.
  --
  -- THE RULE, as confirmed 2026-08-18:
  --   attempt = any OUTBOUND call or text, any duration, answered or not.
  --   reach   = any call in EITHER direction lasting over 15 seconds,
  --             or any INBOUND text.
  -- The 15-second floor applies to inbound calls as well as outbound. It
  -- didn't at first, and 44 of 63 inbound calls carry a zero duration (20
  -- no-answer, 20 voicemail, 2 ringing, 2 sub-15s) -- so a lead who rang and
  -- hung up counted as reached. Inbound TEXTS have no duration to test and
  -- are always genuine engagement, so they qualify on arrival.
  --
  -- NARROWED 2026-08-18: inbound reach is restricted to TYPE_SMS and
  -- TYPE_CALL. It previously accepted any inbound row, which swept in GHL
  -- bookkeeping that isn't the lead doing anything: one lead's "first reach"
  -- was a TYPE_ACTIVITY_CONTACT record, and TYPE_SMS_REACTION (a tapback on
  -- a message) also qualified. Reactions are a judgement call -- a real human
  -- gesture, but not a conversation -- and are excluded for now; add
  -- 'TYPE_SMS_REACTION' to the list above to count them.
  --
  -- NOTE: "reach" here deliberately does NOT require the Lead Notes custom
  -- field the way the separate leadsContacted metric does. Notes are a
  -- data-entry act, not evidence the lead engaged, and gating on them would
  -- make this measure how fast we type rather than how fast we connect.
  --
  -- HISTORY: before 2026-08-18 firstContactHrs read exactly 0 on all 267 of
  -- its stored days. It filtered message events on `opportunity_id is not
  -- null`, but message/call events carry contact_id ONLY (GHL conversations
  -- belong to a contact, not an opportunity), so the predicate matched 0 of
  -- 2,367 message rows every single day and avg() over the empty set
  -- coalesced to 0. Touches now resolve to their lead through contact_id via
  -- that opportunity's OpportunityCreate event, the same join
  -- touchPerActiveLead already used. It also stored a pre-AVERAGED value
  -- while the dashboard's 'avg' calc is sum(total)/sum(count) -- so the
  -- average was being divided a second time. Hence the paired *Count keys.
  with lead_contacts as (
    select opportunity_id, contact_id, min(occurred_at) as opp_created_at
    from ghl_events
    where event_type = 'OpportunityCreate'
      and pipeline_id = PIPE_LEAD_TO_CONTRACT
      and contact_id is not null
    group by opportunity_id, contact_id
  ),
  first_attempts as (
    select lc.opportunity_id, lc.opp_created_at, min(e.occurred_at) as milestone_at
    from lead_contacts lc
    join ghl_events e
      on e.contact_id = lc.contact_id
     and e.event_type in ('OutboundMessage', 'InboundMessage')
     and e.direction = 'outbound'
     and e.message_type in ('TYPE_CALL', 'TYPE_SMS')
     and e.occurred_at >= lc.opp_created_at
    group by lc.opportunity_id, lc.opp_created_at
  ),
  todays_attempts as (
    select extract(epoch from (milestone_at - opp_created_at)) / 3600.0 as hrs
    from first_attempts
    where milestone_at >= day_start and milestone_at < day_end
  )
  select coalesce(sum(hrs), 0), count(*)
    into v_first_attempt_hrs, v_first_attempt_count
  from todays_attempts;

  perform set_kpi_entry('firstAttemptHrs',   target_date, v_first_attempt_hrs);
  perform set_kpi_entry('firstAttemptCount', target_date, v_first_attempt_count);

  with lead_contacts as (
    select opportunity_id, contact_id, min(occurred_at) as opp_created_at
    from ghl_events
    where event_type = 'OpportunityCreate'
      and pipeline_id = PIPE_LEAD_TO_CONTRACT
      and contact_id is not null
    group by opportunity_id, contact_id
  ),
  first_reaches as (
    select lc.opportunity_id, lc.opp_created_at, min(e.occurred_at) as milestone_at
    from lead_contacts lc
    join ghl_events e
      on e.contact_id = lc.contact_id
     and e.occurred_at >= lc.opp_created_at
     and (
       (e.event_type = 'OutboundMessage' and e.message_type = 'TYPE_CALL'
         and coalesce(e.call_duration_secs, 0) > 15)
       or (e.event_type = 'InboundMessage' and e.direction = 'inbound'
             and e.message_type = 'TYPE_SMS')
       or (e.event_type = 'InboundMessage' and e.direction = 'inbound'
             and e.message_type = 'TYPE_CALL' and coalesce(e.call_duration_secs, 0) > 15)
     )
    group by lc.opportunity_id, lc.opp_created_at
  ),
  todays_reaches as (
    select extract(epoch from (milestone_at - opp_created_at)) / 3600.0 as hrs
    from first_reaches
    where milestone_at >= day_start and milestone_at < day_end
  )
  select coalesce(sum(hrs), 0), count(*)
    into v_first_contact_hrs, v_first_contact_count
  from todays_reaches;

  perform set_kpi_entry('firstContactHrs',   target_date, v_first_contact_hrs);
  perform set_kpi_entry('firstContactCount', target_date, v_first_contact_count);

  -- touchPoints: every real call or text logged that day, in or out.
  -- NARROWED 2026-08-18: this counted EVERY row GHL files under
  -- Inbound/OutboundMessage, and 36.5% of those aren't communications at all
  -- -- 796 TYPE_ACTIVITY_OPPORTUNITY/CONTACT bookkeeping rows (pipeline
  -- activity logged as an "outbound message"), 62 campaign voicemail drops
  -- and 4 SMS reactions. Touch totals ran ~57% high as a result: 2,367
  -- all-time became 1,503. Restricted to TYPE_CALL and TYPE_SMS, matching
  -- every other metric in this file. The same narrowing is applied to
  -- touchPerActiveLead below and to both avg_touches_before_* functions.
  perform set_kpi_entry('touchPoints', target_date, (
    select count(*) from ghl_events
    where event_type in ('OutboundMessage', 'InboundMessage')
      and message_type in ('TYPE_CALL', 'TYPE_SMS')
      and occurred_at >= day_start and occurred_at < day_end
  ));

  -- conversationsHad: ADDED 2026-08-18. "Count any inbound or outbound call
  -- that went beyond 15 seconds that occurred within the time period
  -- selected." Unlike touchPoints (every message/call event, any type, any
  -- duration) or leadsContacted (locked once per contact, also requires
  -- Lead Notes to be non-empty), this is a plain daily count of qualifying
  -- call events — no lock table, no per-contact dedup. A contact with three
  -- separate 20s+ calls in one day counts three times: this is a raw
  -- conversation-volume metric, not a per-lead milestone.
  perform set_kpi_entry('conversationsHad', target_date, (
    select count(*) from ghl_events
    where event_type in ('OutboundMessage', 'InboundMessage')
      and message_type = 'TYPE_CALL'
      and coalesce(call_duration_secs, 0) > 15
      and occurred_at >= day_start and occurred_at < day_end
  ));

  -- touchPerActiveLead: NEW 2026-08-15. Trailing-7-day snapshot, as of
  -- target_date, of average touch points (calls+texts, in+out) among
  -- leads that are ACTIVE as of that day — meaning their most-recent known
  -- stage in Lead-->Contract (reconstructed from real stage-change history,
  -- not today's live state, so backfilled days are accurate) is neither
  -- "Deal Closed!" nor "Not a Fit". Touches are matched to a lead via its
  -- contact_id, since message events carry contact_id, not opportunity_id.
  -- Stored as an already-averaged value (unlike other metrics, no paired
  -- count field) since "active as of this day" is a point-in-time snapshot,
  -- not something meant to sum across multiple days — the dashboard reads
  -- it with calc type 'latest' rather than 'avg'.
  --
  -- SUPERSEDED 2026-08-16 for dashboard display — the "avg touch points"
  -- tile now calls avg_touches_before_lost(from, to) live instead (see
  -- below), same reasoning as the *CohortRate7 supersession further down:
  -- the actual ask was "of the leads marked Lost Leads in the selected
  -- window, how many touches did they get before that", a cohort keyed off
  -- Lost Leads entries, not a fixed trailing-7-day snapshot of currently-
  -- active leads. Left running here unchanged — still a useful point-in-
  -- time historical record, and nothing currently reads it, so removing it
  -- would only lose data for no benefit.
  perform set_kpi_entry('touchPerActiveLead', target_date, (
    with latest_stage as (
      select distinct on (opportunity_id)
        opportunity_id, contact_id, stage_id
      from ghl_events
      where event_type in ('OpportunityCreate','OpportunityStageUpdate')
        and pipeline_id = PIPE_LEAD_TO_CONTRACT
        and occurred_at < day_end
      order by opportunity_id, occurred_at desc
    ),
    active_leads as (
      select opportunity_id, contact_id
      from latest_stage
      where stage_id not in (STAGE_DEAL_CLOSED, STAGE_NOT_A_FIT)
        and contact_id is not null
    ),
    touch_counts as (
      select al.opportunity_id, count(e.*) as touches
      from active_leads al
      left join ghl_events e
        on e.contact_id = al.contact_id
       and e.event_type in ('InboundMessage','OutboundMessage')
       and e.message_type in ('TYPE_CALL','TYPE_SMS')   -- real touches only, see touchPoints
       and e.occurred_at >= day_end - interval '7 days'
       and e.occurred_at < day_end
      group by al.opportunity_id
    )
    select coalesce(avg(touches), 0) from touch_counts
  ));

  -- leadsContacted: call >15s AND Lead Notes non-empty, OR inbound SMS reply.
  -- Locked the day the LATER of the two qualifying signals first appears.
  -- FIXED 2026-08-15: added the same leadsProduced membership check as
  -- contractsSent above — a contact only locks as "contacted" if it maps
  -- (via its OpportunityCreate event) to an opportunity already counted in
  -- leadsProduced.
  with call_qualified as (
    select contact_id, occurred_at
    from ghl_events
    where event_type = 'OutboundMessage' and message_type = 'TYPE_CALL'
      and coalesce(call_duration_secs, 0) > 15
  ),
  notes_present as (
    select contact_id, occurred_at
    from ghl_events
    where event_type = 'ContactUpdate'
      and exists (
        select 1 from jsonb_array_elements(coalesce(raw->'customFields','[]'::jsonb)) f
        where f->>'id' = FIELD_LEAD_NOTES and length(coalesce(f->>'value','')) > 0
      )
  ),
  call_path as (
    select cq.contact_id, greatest(cq.occurred_at, np.occurred_at) as qualified_at
    from call_qualified cq
    join notes_present np on np.contact_id = cq.contact_id
  ),
  text_reply_path as (
    select contact_id, occurred_at as qualified_at
    from ghl_events
    where event_type = 'InboundMessage' and message_type = 'TYPE_SMS' and direction = 'inbound'
  ),
  earliest_qualifying as (
    select contact_id, min(qualified_at) as qualified_at
    from (select * from call_path union all select * from text_reply_path) both_paths
    group by contact_id
  )
  insert into ghl_locked_events (metric_key, entity_id, log_date)
  select 'leadsContacted', contact_id, target_date
  from earliest_qualifying
  where qualified_at >= day_start and qualified_at < day_end
    and contact_id not in (select entity_id from ghl_locked_events where metric_key = 'leadsContacted')
    and contact_id in (
      select contact_id from ghl_events
      where event_type = 'OpportunityCreate'
        and pipeline_id = PIPE_LEAD_TO_CONTRACT
        and opportunity_id in (select entity_id from ghl_locked_events where metric_key = 'leadsProduced')
    )
  on conflict (metric_key, entity_id) do nothing;

  perform set_kpi_entry('leadsContacted', target_date, (
    select count(*) from ghl_locked_events where metric_key = 'leadsContacted' and log_date = target_date
  ));

  -- offersPrepared / offerPrepHrs: a lead's FIRST-EVER exit from Vetted
  -- Lead into any other stage, now locked permanently like the other
  -- "first time" metrics (2026-08-14: previously counted every pass
  -- through the stage, including re-entries — now only the first exit
  -- counts, ever). offerPrepHrs averages the real elapsed hours between
  -- that specific entry and exit, however many calendar days apart they
  -- actually were — not clamped to same-day transitions.
  -- FIXED 2026-08-15: added the same leadsProduced membership check used
  -- for the other conversion metrics — an opportunity's exit from Vetted
  -- Lead only locks as offersPrepared if that opportunity is already
  -- counted in leadsProduced. offerPrepHrs inherits this automatically,
  -- since it only averages over entities already locked here.
  with stage_history as (
    select
      opportunity_id,
      stage_id,
      occurred_at,
      lag(stage_id) over (partition by opportunity_id order by occurred_at) as prev_stage_id,
      lag(occurred_at) over (partition by opportunity_id order by occurred_at) as prev_occurred_at
    from ghl_events
    where event_type = 'OpportunityStageUpdate'
      and pipeline_id = PIPE_LEAD_TO_CONTRACT
  ),
  first_exits as (
    select distinct on (opportunity_id) opportunity_id, occurred_at as exit_at, prev_occurred_at as entry_at
    from stage_history
    where prev_stage_id = STAGE_VETTED_LEAD
      and stage_id != STAGE_VETTED_LEAD
    order by opportunity_id, occurred_at asc
  )
  insert into ghl_locked_events (metric_key, entity_id, log_date)
  select 'offersPrepared', opportunity_id, target_date
  from first_exits
  where exit_at >= day_start and exit_at < day_end
    and opportunity_id not in (select entity_id from ghl_locked_events where metric_key = 'offersPrepared')
    and opportunity_id in (select entity_id from ghl_locked_events where metric_key = 'leadsProduced')
  on conflict (metric_key, entity_id) do nothing;

  perform set_kpi_entry('offersPrepared', target_date, (
    select count(*) from ghl_locked_events where metric_key = 'offersPrepared' and log_date = target_date
  ));

  perform set_kpi_entry('offerPrepHrs', target_date, (
    with stage_history as (
      select
        opportunity_id,
        stage_id,
        occurred_at,
        lag(stage_id) over (partition by opportunity_id order by occurred_at) as prev_stage_id,
        lag(occurred_at) over (partition by opportunity_id order by occurred_at) as prev_occurred_at
      from ghl_events
      where event_type = 'OpportunityStageUpdate'
        and pipeline_id = PIPE_LEAD_TO_CONTRACT
    ),
    first_exits as (
      select distinct on (opportunity_id) opportunity_id, occurred_at as exit_at, prev_occurred_at as entry_at
      from stage_history
      where prev_stage_id = STAGE_VETTED_LEAD
        and stage_id != STAGE_VETTED_LEAD
      order by opportunity_id, occurred_at asc
    )
    -- FIXED 2026-08-18: was avg(). offerPrepHrs is consumed by the dashboard's
    -- 'avg' calc, which is sum(offerPrepHrs)/sum(offersPrepared) across the
    -- range -- so storing a pre-averaged value got it divided a second time by
    -- the day's offer count. "Avg time to prepare offer" read 13.8 hrs when
    -- the true figure was 81.4. Same shape bug firstContactHrs and
    -- contractSentHrs had; this was the last one carrying it. offersPrepared
    -- is already the right denominator (same locked population, same day), so
    -- no paired *Count key is needed here.
    select coalesce(sum(extract(epoch from (fe.exit_at - fe.entry_at)) / 3600.0), 0)
    from ghl_locked_events le
    join first_exits fe on fe.opportunity_id = le.entity_id
    where le.metric_key = 'offersPrepared' and le.log_date = target_date
  ));

  -- ---- Cohort-based lead-conversion rates (trailing 7 days ending target_date) ----
  -- SUPERSEDED 2026-08-16 for dashboard display -- pctContacted7/
  -- pctOffered7/pctContract7/pctClosed7 and dealsProduced7 now call the
  -- cohort_lead_conversion(from_date, to_date) function live instead of
  -- reading these fixed-7-day daily snapshots, so the headline tiles
  -- correctly recompute for whatever range the KPI Tracker page has
  -- selected (7/30/90/last month/custom), not just 7 days. Left running
  -- here unchanged -- still a useful point-in-time historical record, and
  -- nothing currently reads it, so removing it would only lose data for
  -- no benefit.
  -- ADDED 2026-08-15: the dashboard's pct* KPIs (pctContacted7, pctOffered7,
  -- pctContract7, pctClosed7) used to divide two independently
  -- time-windowed sums -- leads CONTACTED/OFFERED/SENT/CLOSED in the
  -- trailing 7 days over leads PRODUCED in the trailing 7 days. Those are
  -- different cohorts: a lead produced 10 days ago can still get contacted
  -- today, adding to this week's numerator without ever counting in this
  -- week's denominator. Result: the ratio could (and did) exceed 100%,
  -- even though the numerator-is-a-subset-of-leadsProduced fix above holds
  -- perfectly at the all-time level.
  --
  -- These four *CohortRate7 metrics fix that by asking one question per
  -- day, about one fixed group: of the leads PRODUCED in the trailing 7
  -- days (log_date between target_date-6 and target_date), what
  -- percentage have EVER reached [contacted / offered on / contract sent /
  -- closed] -- checked against full history, not just this window.
  -- Because every one of those checks is already gated to leadsProduced
  -- membership, this can never exceed 100%.
  --
  -- Stored as an already-computed percentage (0-100), matching
  -- touchPerActiveLead's pattern: a point-in-time cohort snapshot, not
  -- something to sum across days, so the dashboard reads it with calc
  -- type 'latest' rather than 'ratio'.
  perform set_kpi_entry('contactedCohortRate7', target_date, (
    with cohort as (
      select le.entity_id as opportunity_id, oc.contact_id
      from ghl_locked_events le
      join ghl_events oc
        on oc.event_type = 'OpportunityCreate'
       and oc.pipeline_id = PIPE_LEAD_TO_CONTRACT
       and oc.opportunity_id = le.entity_id
      where le.metric_key = 'leadsProduced'
        and le.log_date between (target_date - 6) and target_date
    )
    select case when count(*) = 0 then 0 else
      100.0 * count(*) filter (
        where contact_id in (select entity_id from ghl_locked_events where metric_key = 'leadsContacted')
      ) / count(*)
    end
    from cohort
  ));

  -- offeredCohortRate7: CHANGED 2026-08-15 to match leadsOfferedOn's new
  -- locked semantics -- checks lock-table membership instead of a raw
  -- exists() against ghl_events, consistent with the other three cohort
  -- rates.
  perform set_kpi_entry('offeredCohortRate7', target_date, (
    with cohort as (
      select entity_id as opportunity_id
      from ghl_locked_events
      where metric_key = 'leadsProduced'
        and log_date between (target_date - 6) and target_date
    )
    select case when count(*) = 0 then 0 else
      100.0 * count(*) filter (
        where opportunity_id in (select entity_id from ghl_locked_events where metric_key = 'leadsOfferedOn')
      ) / count(*)
    end
    from cohort
  ));

  perform set_kpi_entry('contractSentCohortRate7', target_date, (
    with cohort as (
      select le.entity_id as opportunity_id, oc.contact_id
      from ghl_locked_events le
      join ghl_events oc
        on oc.event_type = 'OpportunityCreate'
       and oc.pipeline_id = PIPE_LEAD_TO_CONTRACT
       and oc.opportunity_id = le.entity_id
      where le.metric_key = 'leadsProduced'
        and le.log_date between (target_date - 6) and target_date
    )
    select case when count(*) = 0 then 0 else
      100.0 * count(*) filter (
        where contact_id in (select entity_id from ghl_locked_events where metric_key = 'contractsSent')
      ) / count(*)
    end
    from cohort
  ));

  perform set_kpi_entry('closedCohortRate7', target_date, (
    with cohort as (
      select entity_id as opportunity_id
      from ghl_locked_events
      where metric_key = 'leadsProduced'
        and log_date between (target_date - 6) and target_date
    )
    select case when count(*) = 0 then 0 else
      100.0 * count(*) filter (
        where opportunity_id in (select entity_id from ghl_locked_events where metric_key = 'dealsProduced')
      ) / count(*)
    end
    from cohort
  ));

end;
$$;

-- ---------------------------------------------------------
-- cohort_lead_conversion(from_date, to_date) — ADDED 2026-08-16
--
-- The four *CohortRate7 metrics above are daily snapshots hardcoded to a
-- trailing 7-day cohort window, written once per day by refresh_ghl_kpis.
-- That's fine as long as the dashboard only ever looks at a 7-day range,
-- but the KPI Tracker page lets the user pick 7/30/90/last month/custom --
-- and reading a 7-day-cohort snapshot through a 90-day lens just shows
-- the most recent day's 7-day number again, silently wrong for anything
-- other than the 7-day view. Same problem hits "Deals produced": it used
-- to just sum the dealsProduced daily counts over whatever range was
-- selected, which counts every deal that CLOSED in that range regardless
-- of whether the underlying lead was produced inside or outside it --
-- not what "deals produced out of leads from the time window selected"
-- means.
--
-- This function replaces both: called live, on demand, with whatever
-- from/to the dashboard's range picker currently has selected (RPC'd
-- straight from index.html via supabase.rpc, not precomputed). It asks
-- one question for one arbitrary window: of the leads PRODUCED between
-- from_date and to_date inclusive, how many (and what %) have EVER gone
-- on to reach each later stage, checked against full history the same
-- way the *CohortRate7 metrics already do. Every count here is a strict
-- subset of `produced`, so the percentages can never exceed 100 and
-- `closed` is exactly the cohort-gated deal count the dashboard needs.
--
-- SECURITY DEFINER so it can read ghl_locked_events/ghl_events (both
-- service-role-only via RLS) the same way refresh_ghl_kpis does, with
-- EXECUTE granted directly to anon/authenticated below -- the underlying
-- tables stay locked down, only this narrow, read-only, aggregate-only
-- function is reachable from the browser.
create or replace function cohort_lead_conversion(from_date date, to_date date)
returns table (
  produced        bigint,
  contacted       bigint,
  offered         bigint,
  contract_sent   bigint,
  closed          bigint,
  pct_contacted   numeric,
  pct_offered     numeric,
  pct_contract_sent numeric,
  pct_closed      numeric
)
language plpgsql
security definer
set search_path = public
as $$
declare
  PIPE_LEAD_TO_CONTRACT constant text := '9wvdoIQrdKYrmeAnfod6';
begin
  return query
  with cohort as (
    select le.entity_id as opportunity_id, oc.contact_id
    from ghl_locked_events le
    join ghl_events oc
      on oc.event_type = 'OpportunityCreate'
     and oc.pipeline_id = PIPE_LEAD_TO_CONTRACT
     and oc.opportunity_id = le.entity_id
    where le.metric_key = 'leadsProduced'
      and le.log_date between from_date and to_date
  ),
  totals as (
    select
      count(*) as produced,
      count(*) filter (
        where contact_id in (select entity_id from ghl_locked_events where metric_key = 'leadsContacted')
      ) as contacted,
      count(*) filter (
        where opportunity_id in (select entity_id from ghl_locked_events where metric_key = 'leadsOfferedOn')
      ) as offered,
      count(*) filter (
        where contact_id in (select entity_id from ghl_locked_events where metric_key = 'contractsSent')
      ) as contract_sent,
      count(*) filter (
        where opportunity_id in (select entity_id from ghl_locked_events where metric_key = 'dealsProduced')
      ) as closed
    from cohort
  )
  select
    t.produced, t.contacted, t.offered, t.contract_sent, t.closed,
    case when t.produced = 0 then 0 else round(100.0 * t.contacted / t.produced, 1) end,
    case when t.produced = 0 then 0 else round(100.0 * t.offered / t.produced, 1) end,
    case when t.produced = 0 then 0 else round(100.0 * t.contract_sent / t.produced, 1) end,
    case when t.produced = 0 then 0 else round(100.0 * t.closed / t.produced, 1) end
  from totals t;
end;
$$;

revoke all on function cohort_lead_conversion(date, date) from public;
grant execute on function cohort_lead_conversion(date, date) to anon, authenticated;

-- ---------------------------------------------------------
-- cohort_from_contacted(from_date, to_date) — ADDED 2026-08-17
--
-- cohort_lead_conversion above anchors its cohort to leads PRODUCED in the
-- selected range -- of leads born in this window, what % ever got
-- contacted/offered/sent a contract/closed. That answers "how well are we
-- following up on fresh leads," but it undercounts the funnel: a lead
-- produced last month that finally gets contacted, offered on, and closed
-- THIS week never shows up in any of those percentages, because it isn't
-- a member of this week's produced cohort.
--
-- This function anchors the cohort differently: of the leads CONTACTED in
-- the selected range (regardless of when they were originally produced),
-- what % of THAT group ever went on to be offered on / sent a contract /
-- closed -- checked against full history, same "ever reached this stage"
-- logic as cohort_lead_conversion, just with a different starting cohort.
-- leadsContacted's lock table is keyed by contact_id, so this resolves
-- each contacted contact to its opportunity (via that contact's
-- OpportunityCreate event in Lead --> Contract) to check the
-- opportunity-keyed lock tables (leadsOfferedOn, dealsProduced), and checks
-- contractsSent directly since that lock table is also contact-keyed.
--
-- SECURITY DEFINER + explicit grants, same reasoning as
-- cohort_lead_conversion: ghl_events/ghl_locked_events stay service-role-
-- only, this narrow read-only aggregate is what's reachable from the
-- browser.
create or replace function cohort_from_contacted(from_date date, to_date date)
returns table (
  contacted         bigint,
  offered           bigint,
  contract_sent     bigint,
  closed            bigint,
  pct_offered       numeric,
  pct_contract_sent numeric,
  pct_closed        numeric
)
language plpgsql
security definer
set search_path = public
as $$
declare
  PIPE_LEAD_TO_CONTRACT constant text := '9wvdoIQrdKYrmeAnfod6';
begin
  return query
  with cohort as (
    select entity_id as contact_id
    from ghl_locked_events
    where metric_key = 'leadsContacted'
      and log_date between from_date and to_date
  ),
  totals as (
    select
      count(*) as contacted,
      count(*) filter (
        where exists (
          select 1 from ghl_events oc
          where oc.event_type = 'OpportunityCreate'
            and oc.pipeline_id = PIPE_LEAD_TO_CONTRACT
            and oc.contact_id = cohort.contact_id
            and oc.opportunity_id in (select entity_id from ghl_locked_events where metric_key = 'leadsOfferedOn')
        )
      ) as offered,
      count(*) filter (
        where contact_id in (select entity_id from ghl_locked_events where metric_key = 'contractsSent')
      ) as contract_sent,
      count(*) filter (
        where exists (
          select 1 from ghl_events oc
          where oc.event_type = 'OpportunityCreate'
            and oc.pipeline_id = PIPE_LEAD_TO_CONTRACT
            and oc.contact_id = cohort.contact_id
            and oc.opportunity_id in (select entity_id from ghl_locked_events where metric_key = 'dealsProduced')
        )
      ) as closed
    from cohort
  )
  select
    t.contacted, t.offered, t.contract_sent, t.closed,
    case when t.contacted = 0 then 0 else round(100.0 * t.offered / t.contacted, 1) end,
    case when t.contacted = 0 then 0 else round(100.0 * t.contract_sent / t.contacted, 1) end,
    case when t.contacted = 0 then 0 else round(100.0 * t.closed / t.contacted, 1) end
  from totals t;
end;
$$;

revoke all on function cohort_from_contacted(date, date) from public;
grant execute on function cohort_from_contacted(date, date) to anon, authenticated;

-- ---------------------------------------------------------
-- avg_touches_before_lost(from_date, to_date) — ADDED 2026-08-16
--
-- Replaces touchPerActiveLead (below, in refresh_ghl_kpis) as the
-- dashboard's "avg touch points" tile. touchPerActiveLead answers "on a
-- given day, how many touches are currently-active leads getting" -- a
-- trailing-7-day snapshot, fixed window, can't be asked over 30/90/custom.
-- The question actually wanted: "of the leads marked Lost Leads during the
-- selected time period, how many times were they touched before that" --
-- a cohort question keyed off WHEN a lead was abandoned, not a daily
-- snapshot of currently-active leads. Same reason cohort_lead_conversion
-- exists instead of the old *CohortRate7 columns: needs to be called live
-- for whatever range the KPI Tracker's picker has selected.
--
-- For every opportunity whose FIRST-EVER entry into the Lost Leads stage
-- falls inside [from_date, to_date] (first-ever, so a lead that bounces
-- into and out of Lost Leads more than once is only ever attributed to
-- the day it was first abandoned -- same pattern as hotLeadsProduced /
-- dealsProduced / offersPrepared above), counts every inbound/outbound
-- message or call event tied to that lead's contact that happened BEFORE
-- the moment it entered Lost Leads. Averages that count across every
-- qualifying lead. touchPoints' own in/out + call/SMS event types are
-- reused unchanged (InboundMessage/OutboundMessage), so "touch" means the
-- same thing here as it does everywhere else on the dashboard.
--
-- SECURITY DEFINER + explicit grants, same reasoning as
-- cohort_lead_conversion: ghl_events/ghl_locked_events stay service-role-
-- only, this narrow read-only aggregate is what's reachable from the
-- browser.
create or replace function avg_touches_before_lost(from_date date, to_date date)
returns table (
  lost_leads  bigint,
  avg_touches numeric
)
language plpgsql
security definer
set search_path = public
as $$
declare
  PIPE_LEAD_TO_CONTRACT constant text := '9wvdoIQrdKYrmeAnfod6';
  STAGE_LOST_LEADS      constant text := 'd2f78e1d-1715-4599-b904-131ee5b3d8c2';
  win_start timestamptz := from_date::timestamptz;
  win_end   timestamptz := (to_date + 1)::timestamptz;
begin
  return query
  with lost_transitions as (
    select distinct on (opportunity_id)
      opportunity_id, contact_id, occurred_at as lost_at
    from ghl_events
    where event_type = 'OpportunityStageUpdate'
      and pipeline_id = PIPE_LEAD_TO_CONTRACT
      and stage_id = STAGE_LOST_LEADS
    order by opportunity_id, occurred_at asc
  ),
  in_window as (
    select * from lost_transitions
    where lost_at >= win_start and lost_at < win_end
  ),
  touch_counts as (
    select
      lt.opportunity_id,
      count(e.*) as touches
    from in_window lt
    left join ghl_events e
      on e.contact_id = lt.contact_id
     and e.event_type in ('InboundMessage', 'OutboundMessage')
     and e.message_type in ('TYPE_CALL', 'TYPE_SMS')   -- real touches only, see touchPoints
     and e.occurred_at < lt.lost_at
    group by lt.opportunity_id
  )
  select count(*), coalesce(avg(touches), 0)
  from touch_counts;
end;
$$;

revoke all on function avg_touches_before_lost(date, date) from public;
grant execute on function avg_touches_before_lost(date, date) to anon, authenticated;

-- ---------------------------------------------------------
-- avg_touches_before_deal(from_date, to_date) — ADDED 2026-08-17
--
-- The mirror image of avg_touches_before_lost above: instead of touches
-- spent on leads that got abandoned, how many touches did a lead get
-- before its deal actually closed. Same cohort shape and same reasoning --
-- of the leads whose FIRST-EVER entry into "Deal Closed!" falls inside
-- [from_date, to_date], counts every inbound/outbound message or call
-- event tied to that lead's contact that happened BEFORE the moment it
-- entered Deal Closed!, then averages that count across every qualifying
-- deal. Same touchPoints event types reused (InboundMessage/
-- OutboundMessage), so "touch" means the same thing here as everywhere
-- else on the dashboard.
--
-- SECURITY DEFINER + explicit grants, same reasoning as
-- avg_touches_before_lost: ghl_events/ghl_locked_events stay service-role-
-- only, this narrow read-only aggregate is what's reachable from the
-- browser.
create or replace function avg_touches_before_deal(from_date date, to_date date)
returns table (
  deals_closed bigint,
  avg_touches  numeric
)
language plpgsql
security definer
set search_path = public
as $$
declare
  PIPE_LEAD_TO_CONTRACT constant text := '9wvdoIQrdKYrmeAnfod6';
  STAGE_DEAL_CLOSED     constant text := '462724b5-24ce-4a16-b198-ba5c290eab85';
  win_start timestamptz := from_date::timestamptz;
  win_end   timestamptz := (to_date + 1)::timestamptz;
begin
  return query
  with deal_transitions as (
    select distinct on (opportunity_id)
      opportunity_id, contact_id, occurred_at as closed_at
    from ghl_events
    where event_type = 'OpportunityStageUpdate'
      and pipeline_id = PIPE_LEAD_TO_CONTRACT
      and stage_id = STAGE_DEAL_CLOSED
    order by opportunity_id, occurred_at asc
  ),
  in_window as (
    select * from deal_transitions
    where closed_at >= win_start and closed_at < win_end
  ),
  touch_counts as (
    select
      dt.opportunity_id,
      count(e.*) as touches
    from in_window dt
    left join ghl_events e
      on e.contact_id = dt.contact_id
     and e.event_type in ('InboundMessage', 'OutboundMessage')
     and e.message_type in ('TYPE_CALL', 'TYPE_SMS')   -- real touches only, see touchPoints
     and e.occurred_at < dt.closed_at
    group by dt.opportunity_id
  )
  select count(*), coalesce(avg(touches), 0)
  from touch_counts;
end;
$$;

revoke all on function avg_touches_before_deal(date, date) from public;
grant execute on function avg_touches_before_deal(date, date) to anon, authenticated;

-- ---------------------------------------------------------
-- purchase_stage_avgs(from_date, to_date) — ADDED 2026-09-02
--
-- Backs the new "Purchase" KPI section: a separate GHL pipeline from
-- PIPE_LEAD_TO_CONTRACT above, covering everything from a signed
-- contract through closing (New Contract -> EMD Confirmed -> DD Phase II
-- -> Funding -> DD Phase III -> Post Closing Docs). For every opportunity
-- in that pipeline whose FIRST-EVER entry into "New Contract" falls
-- inside [from_date, to_date], this reports how many hours passed before
-- that same opportunity's first-ever entry into each of the five
-- downstream stages. Same cohort shape as cohort_lead_conversion /
-- avg_touches_before_lost above: anchored to when the opportunity
-- entered the START stage, checked against full history for when (if
-- ever) it reached each later stage, called live via RPC for whatever
-- date range the KPI Tracker's picker has selected.
--
-- A stage average is NULL, not 0, for the opportunities in the cohort
-- that haven't reached that stage yet — averaging only counts
-- opportunities that actually got there, same reasoning as
-- contractSentAvg only counting contracts that reached "Send Paperwork"
-- above. cohort_count is how the app tells "no opportunities entered New
-- Contract in this window" (genuinely nothing to show) apart from "none
-- of them have reached Funding YET" (still nothing to show for that one
-- field, but a different reason) — see the 'purchaseStageAvg' calc type
-- in index.html, which checks each field individually rather than just
-- cohort_count.
--
-- REQUIRES SETUP BEFORE THIS RETURNS ANYTHING REAL: the seven
-- PLACEHOLDER_* ids below are not real ids. Run `python3 ghl-probe.py`
-- from the repo root (reads GHL_TOKEN/GHL_LOCATION_ID from .env) to
-- print your account's actual pipeline and stage ids and names, then
-- replace every constant below with the real value. The stage names
-- assumed here — New Contract, EMD Confirmed, DD Phase II, Funding, DD
-- Phase III, Post Closing Docs — need to match your GHL pipeline's stage
-- names exactly; rename the constants (not just their values) if yours
-- differ. The SAME seven ids also need to go into the STAGE_NAME_TO_ID
-- map in supabase/functions/ghl-webhook/index.ts, and a GHL Workflow
-- (trigger: Opportunity Stage Changed, scoped to this pipeline, action:
-- the same Webhook action already used for the Lead -> Contract
-- pipeline) needs to be pointed at that same webhook URL — see
-- GHL-WEBHOOK-SETUP.md. Until both sides are wired up with real ids, no
-- rows land in ghl_events for this pipeline and every "Purchase" tile
-- just reads "no data."
--
-- SECURITY DEFINER + explicit grants, same reasoning as
-- cohort_lead_conversion: ghl_events stays service-role-only, this
-- narrow read-only aggregate is what's reachable from the browser.
create or replace function purchase_stage_avgs(from_date date, to_date date)
returns table (
  cohort_count            bigint,
  avg_hrs_to_emd          numeric,
  avg_hrs_to_dd2          numeric,
  avg_hrs_to_funding      numeric,
  avg_hrs_to_dd3          numeric,
  avg_hrs_to_post_closing numeric
)
language plpgsql
security definer
set search_path = public
as $$
declare
  -- FILLED IN 2026-09-06 from the live "Contract --> Close" pipeline via
  -- GHL's Pipelines API (must match STAGE_NAME_TO_ID in ghl-webhook exactly).
  PIPE_PURCHASE           constant text := 'iUibfflR9UO3AaOJuVnl';
  STAGE_NEW_CONTRACT      constant text := 'bfed27d0-4f3b-45a9-9add-07f95f09c3c8';
  STAGE_EMD_CONFIRMED     constant text := 'eb5420cb-274a-4ff8-9208-017ac77f506b';
  STAGE_DD_PHASE_2        constant text := '930f0623-bf08-474d-afbe-acb99849f54b';
  STAGE_FUNDING           constant text := '99ca24af-07a8-4421-aae6-de91e410c789';
  STAGE_DD_PHASE_3        constant text := '778ea064-b865-4c39-88e4-f917368424f6';
  STAGE_POST_CLOSING_DOCS constant text := '30687a3b-2cfb-4a5d-a8f5-745510446923';
  win_start timestamptz := from_date::timestamptz;
  win_end   timestamptz := (to_date + 1)::timestamptz;
begin
  return query
  with new_contract as (
    select distinct on (opportunity_id) opportunity_id, occurred_at as entered_at
    from ghl_events
    where event_type = 'OpportunityStageUpdate'
      and pipeline_id = PIPE_PURCHASE
      and stage_id = STAGE_NEW_CONTRACT
    order by opportunity_id, occurred_at asc
  ),
  cohort as (
    select * from new_contract
    where entered_at >= win_start and entered_at < win_end
  ),
  first_stage as (
    -- First-ever entry into each downstream stage, for any opportunity in
    -- the pipeline (not just cohort members yet) — narrowed to the
    -- cohort by the joins below.
    select opportunity_id, stage_id, min(occurred_at) as entered_at
    from ghl_events
    where event_type = 'OpportunityStageUpdate'
      and pipeline_id = PIPE_PURCHASE
      and stage_id in (STAGE_EMD_CONFIRMED, STAGE_DD_PHASE_2, STAGE_FUNDING, STAGE_DD_PHASE_3, STAGE_POST_CLOSING_DOCS)
    group by opportunity_id, stage_id
  ),
  hrs as (
    select
      extract(epoch from (fs_emd.entered_at  - c.entered_at)) / 3600.0 as hrs_to_emd,
      extract(epoch from (fs_dd2.entered_at  - c.entered_at)) / 3600.0 as hrs_to_dd2,
      extract(epoch from (fs_fund.entered_at - c.entered_at)) / 3600.0 as hrs_to_funding,
      extract(epoch from (fs_dd3.entered_at  - c.entered_at)) / 3600.0 as hrs_to_dd3,
      extract(epoch from (fs_post.entered_at - c.entered_at)) / 3600.0 as hrs_to_post_closing
    from cohort c
    left join first_stage fs_emd  on fs_emd.opportunity_id  = c.opportunity_id and fs_emd.stage_id  = STAGE_EMD_CONFIRMED
    left join first_stage fs_dd2  on fs_dd2.opportunity_id  = c.opportunity_id and fs_dd2.stage_id  = STAGE_DD_PHASE_2
    left join first_stage fs_fund on fs_fund.opportunity_id = c.opportunity_id and fs_fund.stage_id = STAGE_FUNDING
    left join first_stage fs_dd3  on fs_dd3.opportunity_id  = c.opportunity_id and fs_dd3.stage_id  = STAGE_DD_PHASE_3
    left join first_stage fs_post on fs_post.opportunity_id = c.opportunity_id and fs_post.stage_id = STAGE_POST_CLOSING_DOCS
  )
  select
    (select count(*) from cohort),
    round(avg(hrs_to_emd)::numeric, 1),
    round(avg(hrs_to_dd2)::numeric, 1),
    round(avg(hrs_to_funding)::numeric, 1),
    round(avg(hrs_to_dd3)::numeric, 1),
    round(avg(hrs_to_post_closing)::numeric, 1)
  from hrs;
end;
$$;

revoke all on function purchase_stage_avgs(date, date) from public;
grant execute on function purchase_stage_avgs(date, date) to anon, authenticated;

-- ---------------------------------------------------------
-- refresh_sc_process_kpis — Smarter Contact processing-time, ADDED
-- 2026-08-16
--
-- Replaces the lead-entry-lag Edge Function, which required a paid
-- Zapier plan (Code by Zapier + Webhooks by Zapier, on top of the base
-- 2-step Export Contact -> Add/Update Contact zap -- Zapier's Free plan
-- caps every zap at exactly 2 steps, trigger + action, full stop,
-- regardless of which apps are used). This version does zero computation
-- in Zapier: the same 2-step zap now also maps the trigger's raw,
-- comma-joined "Message History Date" list straight into a GHL custom
-- field (SMS Reply At, contact-level, id u6uszYSPjmajNbSS2NbF) with no
-- Code step needed. ghl-hourly-poll's pollContacts() captures that raw
-- text plus the contact's own GHL dateAdded into ghl_contact_state on
-- every poll (see that column's comment above). All the actual math
-- happens here:
--   - "second message" = the lead's reply, per the original convention
--     (message #1 assumed to be our own outbound opener).
--   - lag = the contact's GHL creation time minus that reply time.
--   - same 0-168h plausibility guard the old Edge Function used, for the
--     same reason: reject anything wildly implausible (bad mapping, a
--     backfilled contact with stale message history, etc.) rather than
--     let it silently poison the average.
--
-- Feeds the SAME kpi_entries keys as before -- scProcessHrs,
-- scLeadsProcessed -- but via overwrite (set_kpi_entry), not the
-- additive increment_kpi_entry the old Edge Function used. Only one
-- writer should ever touch these keys at a time; now that this function
-- is live, the lead-entry-lag Edge Function's Zapier steps (Code +
-- Webhooks) should be removed from the zap -- they're no longer needed
-- and were the only reason that zap couldn't run on Zapier's Free plan.
--
-- Called once per poll for today + yesterday, same pattern as
-- refresh_ghl_kpis (see ghl-hourly-poll's runRollup()). Safe to re-run
-- for any date any number of times -- always recomputes fully from
-- ghl_contact_state's current snapshot rather than accumulating.
create or replace function refresh_sc_process_kpis(target_date date)
returns void
language plpgsql
security definer
as $$
declare
  -- Central days — see the note in refresh_ghl_kpis above.
  day_start timestamptz := (target_date::timestamp) at time zone 'America/Chicago';
  day_end   timestamptz := ((target_date + 1)::timestamp) at time zone 'America/Chicago';
begin
  perform set_kpi_entry('scLeadsProcessed', target_date, (
    select count(*)
    from (
      select
        cs.contact_date_added,
        (string_to_array(cs.sms_reply_at_raw, ','))[2]::timestamptz as reply_at
      from ghl_contact_state cs
      where cs.contact_date_added >= day_start and cs.contact_date_added < day_end
        and cs.sms_reply_at_raw is not null
        and array_length(string_to_array(cs.sms_reply_at_raw, ','), 1) >= 2
    ) x
    where extract(epoch from (x.contact_date_added - x.reply_at)) / 3600.0 between 0 and 168
  ));

  perform set_kpi_entry('scProcessHrs', target_date, (
    select coalesce(avg(lag_hrs), 0)
    from (
      select extract(epoch from (x.contact_date_added - x.reply_at)) / 3600.0 as lag_hrs
      from (
        select
          cs.contact_date_added,
          (string_to_array(cs.sms_reply_at_raw, ','))[2]::timestamptz as reply_at
        from ghl_contact_state cs
        where cs.contact_date_added >= day_start and cs.contact_date_added < day_end
          and cs.sms_reply_at_raw is not null
          and array_length(string_to_array(cs.sms_reply_at_raw, ','), 1) >= 2
      ) x
    ) y
    where lag_hrs between 0 and 168
  ));
end;
$$;

-- ---------------------------------------------------------
-- lead_engagement_stats(from_date, to_date) — ADDED 2026-12-12
--
-- Backs the "Initial Lead Engagement" tile and the "Effort to reach"
-- rows in the Avg time to first contact breakdown. Live, for whatever
-- range the KPI tracker has selected, same pattern as
-- avg_touches_before_lost / avg_touches_before_deal.
--
-- A "touch" here is one of OUR outbound calls or texts (direction =
-- 'outbound', TYPE_CALL or TYPE_SMS). The seller's replies don't count.
-- Each lead's clock starts at its OpportunityCreate in Lead --> Contract.
--
--   priority_leads / priority_avg_touches
--   call_ready_leads / call_ready_avg_touches
--     Leads CREATED in the range that have ever been in the "Priority
--     Offer Ready" / "Call Ready" stage (moved there, or created straight
--     into it). For each, our outbound touches in the first 72 hours after
--     creation, averaged. Leads whose 72 hours aren't over yet are left out,
--     so a lead created this morning doesn't drag the average down.
--
--   reached_leads / avg_touches_to_contact / avg_calls_to_contact
--     Leads whose FIRST REACH falls in the range — the same moment and the
--     same bucketing as Avg time to first contact (a call either way over
--     15 seconds, or an inbound text). For each, our outbound calls+texts
--     from creation up to and including that moment, and separately just
--     the outbound calls, averaged. The call that finally connects counts
--     as an attempt.
-- ---------------------------------------------------------
create or replace function lead_engagement_stats(from_date date, to_date date)
returns table (
  priority_leads          bigint,
  priority_avg_touches    numeric,
  call_ready_leads        bigint,
  call_ready_avg_touches  numeric,
  reached_leads           bigint,
  avg_touches_to_contact  numeric,
  avg_calls_to_contact    numeric
)
language plpgsql
security definer
set search_path = public
as $$
declare
  PIPE_LEAD_TO_CONTRACT constant text := '9wvdoIQrdKYrmeAnfod6';
  STAGE_PRIORITY_OFFER  constant text := 'eaf42c26-3d83-4bc1-bf20-f4974f0bf741';
  STAGE_CALL_READY      constant text := '03fee1af-2b27-4864-b5a2-c1cfb058af9c';
  win_start timestamptz := from_date::timestamptz;
  win_end   timestamptz := (to_date + 1)::timestamptz;
begin
  return query
  with leads as (
    select opportunity_id, contact_id, min(occurred_at) as created_at
    from ghl_events
    where event_type = 'OpportunityCreate'
      and pipeline_id = PIPE_LEAD_TO_CONTRACT
      and contact_id is not null
    group by opportunity_id, contact_id
  ),
  stage_hits as (
    select distinct opportunity_id, stage_id
    from ghl_events
    where event_type in ('OpportunityStageUpdate', 'OpportunityCreate')
      and pipeline_id = PIPE_LEAD_TO_CONTRACT
      and stage_id in (STAGE_PRIORITY_OFFER, STAGE_CALL_READY)
  ),
  outbound as (
    select contact_id, occurred_at, message_type
    from ghl_events
    where event_type in ('OutboundMessage', 'InboundMessage')
      and direction = 'outbound'
      and message_type in ('TYPE_CALL', 'TYPE_SMS')
      and contact_id is not null
  ),
  -- Created in range, 72 hours already elapsed.
  cohort as (
    select l.* from leads l
    where l.created_at >= win_start and l.created_at < win_end
      and l.created_at + interval '3 days' <= now()
  ),
  first3 as (
    select c.opportunity_id,
           (select count(*) from outbound o
             where o.contact_id = c.contact_id
               and o.occurred_at >= c.created_at
               and o.occurred_at <  c.created_at + interval '3 days') as touches
    from cohort c
  ),
  pri as (
    select f.touches from first3 f
    join stage_hits s on s.opportunity_id = f.opportunity_id and s.stage_id = STAGE_PRIORITY_OFFER
  ),
  cr as (
    select f.touches from first3 f
    join stage_hits s on s.opportunity_id = f.opportunity_id and s.stage_id = STAGE_CALL_READY
  ),
  first_reach as (
    select l.opportunity_id, l.contact_id, l.created_at, min(e.occurred_at) as reached_at
    from leads l
    join ghl_events e
      on e.contact_id = l.contact_id
     and e.occurred_at >= l.created_at
     and (
       (e.event_type = 'OutboundMessage' and e.message_type = 'TYPE_CALL'
         and coalesce(e.call_duration_secs, 0) > 15)
       or (e.event_type = 'InboundMessage' and e.direction = 'inbound'
             and e.message_type = 'TYPE_SMS')
       or (e.event_type = 'InboundMessage' and e.direction = 'inbound'
             and e.message_type = 'TYPE_CALL' and coalesce(e.call_duration_secs, 0) > 15)
     )
    group by l.opportunity_id, l.contact_id, l.created_at
  ),
  reached as (
    select r.opportunity_id,
           count(o.*) as touches,
           count(o.*) filter (where o.message_type = 'TYPE_CALL') as calls
    from first_reach r
    left join outbound o
      on o.contact_id = r.contact_id
     and o.occurred_at >= r.created_at
     and o.occurred_at <= r.reached_at
    where r.reached_at >= win_start and r.reached_at < win_end
    group by r.opportunity_id
  )
  select
    (select count(*) from pri),
    (select coalesce(round(avg(touches), 2), 0) from pri),
    (select count(*) from cr),
    (select coalesce(round(avg(touches), 2), 0) from cr),
    (select count(*) from reached),
    (select coalesce(round(avg(touches), 2), 0) from reached),
    (select coalesce(round(avg(calls), 2), 0) from reached);
end;
$$;

revoke all on function lead_engagement_stats(date, date) from public;
grant execute on function lead_engagement_stats(date, date) to anon, authenticated;
