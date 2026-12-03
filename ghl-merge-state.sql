-- =========================================================
-- ghl_merge_contacts / ghl_merge_opportunities  (2026-10-07)
-- Compare-and-write for the ghl-hourly-poll Edge Function, done inside
-- Postgres. The poller used to SELECT stored state for every page of
-- contacts and opportunities and re-upsert all of them on every run; those
-- SELECT responses were most of the project's egress and got it suspended
-- (8.85 GB of 5.5 GB, Oct 2026). Now each page goes in and only rows that
-- actually changed are written and returned.
-- =========================================================

create or replace function public.ghl_merge_contacts(p_rows jsonb)
returns table(contact_id text, prev_found boolean, prev_contract_status_sent boolean,
              prev_lead_notes_nonempty boolean, prev_zillow_listing_url text)
language sql security definer set search_path = public as $$
  with incoming as (
    select distinct on (x.contact_id) x.*
    from jsonb_to_recordset(p_rows) as x(
      contact_id text, contract_status_sent boolean, lead_notes_nonempty boolean,
      last_seen_updated_at timestamptz, contact_date_added timestamptz,
      sms_reply_at_raw text, zillow_listing_url text)
    where x.contact_id is not null
  ),
  diff as (
    select i.*, (s.contact_id is not null) as found,
           s.contract_status_sent as p_sent, s.lead_notes_nonempty as p_notes,
           s.zillow_listing_url as p_zillow
    from incoming i
    left join public.ghl_contact_state s on s.contact_id = i.contact_id
    where s.contact_id is null
       or s.contract_status_sent is distinct from i.contract_status_sent
       or s.lead_notes_nonempty  is distinct from i.lead_notes_nonempty
       or s.last_seen_updated_at is distinct from i.last_seen_updated_at
       or s.contact_date_added   is distinct from i.contact_date_added
       or s.sms_reply_at_raw     is distinct from i.sms_reply_at_raw
       or s.zillow_listing_url   is distinct from i.zillow_listing_url
  ),
  up as (
    insert into public.ghl_contact_state as t
      (contact_id, contract_status_sent, lead_notes_nonempty, last_seen_updated_at,
       contact_date_added, sms_reply_at_raw, zillow_listing_url, updated_at)
    select d.contact_id, d.contract_status_sent, d.lead_notes_nonempty, d.last_seen_updated_at,
           d.contact_date_added, d.sms_reply_at_raw, d.zillow_listing_url, now()
    from diff d
    on conflict (contact_id) do update set
      contract_status_sent = excluded.contract_status_sent,
      lead_notes_nonempty  = excluded.lead_notes_nonempty,
      last_seen_updated_at = excluded.last_seen_updated_at,
      contact_date_added   = excluded.contact_date_added,
      sms_reply_at_raw     = excluded.sms_reply_at_raw,
      zillow_listing_url   = excluded.zillow_listing_url,
      updated_at           = now()
    returning 1
  )
  select d.contact_id, d.found, d.p_sent, d.p_notes, d.p_zillow from diff d;
$$;

create or replace function public.ghl_merge_opportunities(p_rows jsonb)
returns table(opportunity_id text, prev_found boolean, prev_stage_id text)
language sql security definer set search_path = public as $$
  with incoming as (
    select distinct on (x.opportunity_id) x.*
    from jsonb_to_recordset(p_rows) as x(
      opportunity_id text, pipeline_id text, stage_id text,
      last_stage_change_at timestamptz, contact_id text)
    where x.opportunity_id is not null
  ),
  diff as (
    select i.*, (s.opportunity_id is not null) as found, s.stage_id as p_stage
    from incoming i
    left join public.ghl_opportunity_state s on s.opportunity_id = i.opportunity_id
    where s.opportunity_id is null
       or s.stage_id             is distinct from i.stage_id
       or s.pipeline_id          is distinct from i.pipeline_id
       or s.last_stage_change_at is distinct from i.last_stage_change_at
       or s.contact_id           is distinct from i.contact_id
  ),
  up as (
    insert into public.ghl_opportunity_state as t
      (opportunity_id, pipeline_id, stage_id, last_stage_change_at, contact_id, updated_at)
    select d.opportunity_id, d.pipeline_id, d.stage_id, d.last_stage_change_at, d.contact_id, now()
    from diff d
    on conflict (opportunity_id) do update set
      pipeline_id = excluded.pipeline_id,
      stage_id = excluded.stage_id,
      last_stage_change_at = excluded.last_stage_change_at,
      contact_id = excluded.contact_id,
      updated_at = now()
    returning 1
  )
  select d.opportunity_id, d.found, d.p_stage from diff d;
$$;

revoke execute on function public.ghl_merge_contacts(jsonb), public.ghl_merge_opportunities(jsonb) from public, anon, authenticated;
grant execute on function public.ghl_merge_contacts(jsonb), public.ghl_merge_opportunities(jsonb) to service_role;

-- Poll cadence: every 10 minutes (was every 5).
-- select cron.alter_job(job_id := 1, schedule := '*/10 * * * *');
