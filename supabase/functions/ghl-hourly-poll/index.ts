const GHL_TOKEN = Deno.env.get("GHL_TOKEN");
const GHL_LOCATION_ID = Deno.env.get("GHL_LOCATION_ID");
const ROLLUP_SECRET = Deno.env.get("ROLLUP_SECRET");
const TIMEZONE = Deno.env.get("ROLLUP_TIMEZONE") || "America/Chicago";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL");
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");

const GHL_BASE = "https://services.leadconnectorhq.com";
const GHL_API_VERSION = "2021-07-28";
const FIELD_CONTRACT_STATUS = "SsD1lNNGo0UKFQG0K4Ti";
const FIELD_LEAD_NOTES = "u19ve7mWJJUctzbrAqZ7";
// SMS Reply At -- fed by the SC->GHL Zap's "Add/Update Contact" action with
// the raw comma-joined Message History Date list; refresh_sc_process_kpis()
// parses it in SQL. CHANGED 2026-11-24: the original field
// (u6uszYSPjmajNbSS2NbF) was deleted in GHL and recreated in the
// "Utopian CRM KPIs + Tracking" folder with the same key. The id is now
// looked up by fieldKey on every run (resolveSmsReplyAtField), so a future
// re-creation keeps working with no code change. The old id is only a
// fallback if the lookup fails.
const SMS_REPLY_AT_KEY = "contact.sms_reply_at";
const FIELD_SMS_REPLY_AT_FALLBACK = "u6uszYSPjmajNbSS2NbF";
let FIELD_SMS_REPLY_AT = FIELD_SMS_REPLY_AT_FALLBACK;
// Zillow Listing -- Closing and Marketing section. Set as a secret
// (GHL_FIELD_ZILLOW_LISTING) rather than hardcoded like the fields above,
// since the id wasn't known at the time this was written: run
// `python3 ghl-probe.py` (section "4b. CUSTOM FIELDS"), find the field
// named "Zillow Listing", copy its `id`, and add it as a Supabase Edge
// Function secret of that name. Until that secret is set this sync step
// is a no-op -- no field will ever match an empty id.
const FIELD_ZILLOW_LISTING = Deno.env.get("GHL_FIELD_ZILLOW_LISTING") || "";

/* BANDWIDTH (2026-10-07). This function used to SELECT the stored state for
   every page of contacts and opportunities, then re-upsert every row, on
   every run. Run every 5 minutes, those SELECT responses alone came to
   roughly 1 MB a run -- most of the 8.85 GB that got the project suspended in
   October. The compare now happens inside Postgres (ghl_merge_contacts /
   ghl_merge_opportunities): the page goes in, and only rows that actually
   changed are written and come back. An unchanged page returns "[]". */

/* FIXED 2026-12-12 -- two conversation-sync bugs.
   1. From 2026-11-26 every conversation insert failed with PostgREST
      "All object keys must match": JSON.stringify drops keys whose value is
      undefined, so one message missing e.g. messageType gave that row fewer
      keys than the rest and the whole batch was rejected -- and because the
      conversation state is only saved after the insert, the same batch failed
      every run. No calls or texts were recorded for 16 days. sbInsert now
      gives every row the full key set, with null for anything missing.
   2. An outbound call fetched while it was still ringing was stored with no
      duration and never looked at again (the conversation was marked seen),
      so ~115 real calls since June never counted as conversations. A
      conversation whose newest unseen message is a call still in progress is
      now skipped until the call finishes; ?stage=repair re-reads the calls
      already stored mid-ring. */
const IN_PROGRESS_CALL = new Set(["ringing", "in-progress", "initiated", "queued"]);
const IN_PROGRESS_MAX_AGE_MS = 3 * 60 * 60 * 1000; // give up waiting after 3 hours

const UA =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " +
  "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36";

const FETCH_TIMEOUT_MS = 12_000;
const OPP_BUDGET_MS = 25_000;
const CONTACT_BUDGET_MS = 55_000;
const CONVO_SCAN_BUDGET_MS = 85_000;
const REPAIR_BUDGET_MS = 120_000;

async function ghlGet(path: string) {
  const res = await fetch(`${GHL_BASE}${path}`, {
    signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    headers: {
      Authorization: `Bearer ${GHL_TOKEN}`,
      Version: GHL_API_VERSION,
      Accept: "application/json",
      "User-Agent": UA,
    },
  });
  if (!res.ok) {
    throw new Error(`GHL GET ${path} failed: ${res.status} ${await res.text()}`);
  }
  return res.json();
}

// Finds the current id of the SMS Reply At contact field by its key.
async function resolveSmsReplyAtField() {
  const data = await ghlGet(`/locations/${GHL_LOCATION_ID}/customFields?model=contact`);
  const fields: Array<Record<string, unknown>> = data.customFields ?? [];
  const f = fields.find((x) => x.fieldKey === SMS_REPLY_AT_KEY);
  if (f?.id) {
    FIELD_SMS_REPLY_AT = String(f.id);
    return { id: FIELD_SMS_REPLY_AT, source: "lookup" };
  }
  return { id: FIELD_SMS_REPLY_AT, source: "fallback (key not found)" };
}

const sbHeaders = () => ({
  "content-type": "application/json",
  apikey: SERVICE_ROLE_KEY!,
  authorization: `Bearer ${SERVICE_ROLE_KEY}`,
});

// PostgREST bulk inserts require every object to carry the same keys. Fill
// any key a row lacks (or holds as undefined) with null. See FIXED 2026-12-12.
function uniformRows(rows: Record<string, unknown>[]) {
  const keys = new Set<string>();
  rows.forEach((r) => Object.keys(r).forEach((k) => keys.add(k)));
  return rows.map((r) => {
    const out: Record<string, unknown> = {};
    keys.forEach((k) => { out[k] = r[k] === undefined ? null : r[k]; });
    return out;
  });
}

async function sbInsert(table: string, rows: Record<string, unknown>[]) {
  if (rows.length === 0) return;
  const res = await fetch(`${SUPABASE_URL}/rest/v1/${table}`, {
    method: "POST",
    signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    headers: { ...sbHeaders(), prefer: "return=minimal" },
    body: JSON.stringify(uniformRows(rows)),
  });
  if (!res.ok) throw new Error(`Insert into ${table} failed: ${res.status} ${await res.text()}`);
}

async function sbUpsert(table: string, rows: Record<string, unknown>[], onConflict: string) {
  if (rows.length === 0) return;
  const res = await fetch(`${SUPABASE_URL}/rest/v1/${table}?on_conflict=${onConflict}`, {
    method: "POST",
    signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    headers: { ...sbHeaders(), prefer: "resolution=merge-duplicates,return=minimal" },
    body: JSON.stringify(uniformRows(rows)),
  });
  if (!res.ok) throw new Error(`Upsert into ${table} failed: ${res.status} ${await res.text()}`);
}

async function sbSelect(table: string, query: string) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/${table}?${query}`, {
    signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    headers: sbHeaders(),
  });
  if (!res.ok) throw new Error(`Select from ${table} failed: ${res.status} ${await res.text()}`);
  return res.json();
}

async function sbRpc(fn: string, args: Record<string, unknown>) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: "POST",
    signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    headers: sbHeaders(),
    body: JSON.stringify(args),
  });
  if (!res.ok) throw new Error(`rpc ${fn} failed: ${res.status} ${await res.text()}`);
  const text = await res.text();
  return text ? JSON.parse(text) : null;
}

// PATCHes one row by its primary key `id` -- used for the Zillow-listing
// sync below, which needs to write a specific property (matched by
// property_id, not itself a unique key) rather than upsert on a column
// that could collide across rows.
async function sbPatchById(table: string, id: string, fields: Record<string, unknown>) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/${table}?id=eq.${encodeURIComponent(id)}`, {
    method: "PATCH",
    signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    headers: { ...sbHeaders(), prefer: "return=minimal" },
    body: JSON.stringify(fields),
  });
  if (!res.ok) throw new Error(`Patch ${table}#${id} failed: ${res.status} ${await res.text()}`);
}

function contractSent(customFields: Array<{ id?: string; value?: string }>): boolean {
  const f = customFields?.find((x) => x.id === FIELD_CONTRACT_STATUS);
  return !!f?.value && /sent/i.test(f.value);
}

function leadNotesNonEmpty(customFields: Array<{ id?: string; value?: string }>): boolean {
  const f = customFields?.find((x) => x.id === FIELD_LEAD_NOTES);
  return !!f?.value && f.value.length > 0;
}

function smsReplyAtRaw(customFields: Array<{ id?: string; value?: unknown }>): string | null {
  const f = customFields?.find((x) => x.id === FIELD_SMS_REPLY_AT);
  return typeof f?.value === "string" && f.value.length > 0 ? f.value : null;
}

// Reads the Zillow Listing custom field. Blank/whitespace-only values come
// back as null (not ""), so a contact with the field cleared in GHL doesn't
// look "changed" relative to one that's just never had it set.
function zillowListingUrl(customFields: Array<{ id?: string; value?: unknown }>): string | null {
  if (!FIELD_ZILLOW_LISTING) return null;
  const f = customFields?.find((x) => x.id === FIELD_ZILLOW_LISTING);
  const v = typeof f?.value === "string" ? f.value.trim() : "";
  return v.length > 0 ? v : null;
}

function callMeta(m: Record<string, unknown>) {
  return (m.meta as Record<string, unknown>)?.call as Record<string, unknown> | undefined;
}

function callStillInProgress(m: Record<string, unknown>): boolean {
  const call = callMeta(m);
  if (!call) return false;
  const status = String(call.status ?? m.status ?? "").toLowerCase();
  if (!IN_PROGRESS_CALL.has(status)) return false;
  const added = new Date(m.dateAdded as string).getTime();
  return Number.isNaN(added) || Date.now() - added < IN_PROGRESS_MAX_AGE_MS;
}

async function pollOpportunities(startedAt: number) {
  const events: Record<string, unknown>[] = [];
  let pages = 0;
  let changed = 0;
  let hitBudget = false;
  const seenIds = new Set<string>();

  let startAfter: string | undefined;
  let startAfterId: string | undefined;
  while (true) {
    if (Date.now() - startedAt > OPP_BUDGET_MS) { hitBudget = true; break; }
    pages++;
    let path = `/opportunities/search?location_id=${GHL_LOCATION_ID}&limit=100`;
    if (startAfter && startAfterId) {
      path += `&startAfter=${startAfter}&startAfterId=${startAfterId}`;
    }
    const data = await ghlGet(path);
    const opps: Array<Record<string, unknown>> = data.opportunities ?? [];
    if (opps.length === 0) break;

    const byId = new Map<string, Record<string, unknown>>();
    const rows = opps.map((o) => {
      const oppId = o.id as string;
      seenIds.add(oppId);
      byId.set(oppId, o);
      const contactId =
        (o.relations as Array<Record<string, unknown>>)?.find((r) => r.objectKey === "contact")
          ?.recordId as string | undefined ?? (o.contactId as string | undefined);
      return {
        opportunity_id: oppId,
        pipeline_id: o.pipelineId ?? null,
        stage_id: o.pipelineStageId ?? null,
        last_stage_change_at: o.lastStageChangeAt ?? null,
        contact_id: contactId ?? null,
      };
    });

    // Writes the changed rows and returns just those, with what was stored before.
    const diffs: Array<{ opportunity_id: string; prev_found: boolean; prev_stage_id: string | null }> =
      (await sbRpc("ghl_merge_opportunities", { p_rows: rows })) ?? [];
    changed += diffs.length;
    const rowById = new Map(rows.map((r) => [r.opportunity_id, r]));

    for (const d of diffs) {
      const o = byId.get(d.opportunity_id)!;
      const r = rowById.get(d.opportunity_id)!;
      if (!d.prev_found) {
        events.push({
          event_type: "OpportunityCreate",
          occurred_at: o.createdAt,
          opportunity_id: r.opportunity_id,
          contact_id: r.contact_id,
          pipeline_id: r.pipeline_id,
          stage_id: r.stage_id,
          raw: o,
        });
      }
      if (!d.prev_found || d.prev_stage_id !== r.stage_id) {
        events.push({
          event_type: "OpportunityStageUpdate",
          occurred_at: (o.lastStageChangeAt as string) ?? new Date().toISOString(),
          opportunity_id: r.opportunity_id,
          contact_id: r.contact_id,
          pipeline_id: r.pipeline_id,
          stage_id: r.stage_id,
          raw: o,
        });
      }
    }

    const meta = data.meta ?? {};
    if (!meta.startAfter || !meta.startAfterId || opps.length < 100) break;
    startAfter = String(meta.startAfter);
    startAfterId = String(meta.startAfterId);
  }

  await sbInsert("ghl_events", events);
  return { count: events.length, changed, pages, hitBudget, uniqueIds: seenIds.size };
}

async function pollContacts(startedAt: number) {
  const events: Record<string, unknown>[] = [];
  // contact_id -> new Zillow Listing URL, for contacts whose value changed
  // since the last poll. Matched against properties.property_id (which is
  // set to the same id as the GHL contact that produced that property) and
  // written into properties.listing_url once the page loop finishes.
  const zillowChanges = new Map<string, string>();
  let pages = 0;
  let changed = 0;
  let hitBudget = false;
  const seenIds = new Set<string>();

  let startAfter: string | undefined;
  let startAfterId: string | undefined;
  while (true) {
    if (Date.now() - startedAt > CONTACT_BUDGET_MS) { hitBudget = true; break; }
    pages++;
    let path = `/contacts/?locationId=${GHL_LOCATION_ID}&limit=100`;
    if (startAfter && startAfterId) {
      path += `&startAfter=${startAfter}&startAfterId=${startAfterId}`;
    }
    const data = await ghlGet(path);
    const contacts: Array<Record<string, unknown>> = data.contacts ?? [];
    if (contacts.length === 0) break;

    const extra = new Map<string, { customFields: unknown; dateUpdated: string }>();
    const rows = contacts.map((c) => {
      const contactId = c.id as string;
      seenIds.add(contactId);
      const customFields = (c.customFields ?? []) as Array<{ id?: string; value?: unknown }>;
      const dateUpdated = (c.dateUpdated as string) ?? new Date().toISOString();
      extra.set(contactId, { customFields, dateUpdated });
      return {
        contact_id: contactId,
        contract_status_sent: contractSent(customFields as Array<{ id?: string; value?: string }>),
        lead_notes_nonempty: leadNotesNonEmpty(customFields as Array<{ id?: string; value?: string }>),
        last_seen_updated_at: dateUpdated,
        contact_date_added: c.dateAdded ?? null,
        sms_reply_at_raw: smsReplyAtRaw(customFields),
        zillow_listing_url: zillowListingUrl(customFields),
      };
    });

    const diffs: Array<{
      contact_id: string; prev_found: boolean;
      prev_contract_status_sent: boolean | null; prev_lead_notes_nonempty: boolean | null;
      prev_zillow_listing_url: string | null;
    }> = (await sbRpc("ghl_merge_contacts", { p_rows: rows })) ?? [];
    changed += diffs.length;
    const rowById = new Map(rows.map((r) => [r.contact_id, r]));

    for (const d of diffs) {
      const r = rowById.get(d.contact_id)!;
      const x = extra.get(d.contact_id)!;
      const sentChanged = r.contract_status_sent && !(d.prev_contract_status_sent ?? false);
      const notesChanged = r.lead_notes_nonempty && !(d.prev_lead_notes_nonempty ?? false);
      // Only a genuine change triggers a sync -- not "has a value" -- so a
      // property someone already fixed up by hand in the CRM isn't silently
      // overwritten on every run with the same GHL value.
      const zillowChanged = r.zillow_listing_url !== null && r.zillow_listing_url !== (d.prev_zillow_listing_url ?? null);
      if (zillowChanged) zillowChanges.set(d.contact_id, r.zillow_listing_url as string);

      if (sentChanged || notesChanged || zillowChanged) {
        events.push({
          event_type: "ContactUpdate",
          occurred_at: x.dateUpdated,
          contact_id: d.contact_id,
          raw: { customFields: x.customFields, dateUpdated: x.dateUpdated },
        });
      }
    }

    const meta = data.meta ?? {};
    if (!meta.startAfter || !meta.startAfterId || contacts.length < 100) break;
    startAfter = String(meta.startAfter);
    startAfterId = String(meta.startAfterId);
  }

  await sbInsert("ghl_events", events);

  // Push changed Zillow Listing values into their matching property. A
  // property's Property ID field is set (by whoever produced the deal) to
  // the same value as the GHL contact id it came from, so that's the join key.
  let zillowSynced = 0;
  if (zillowChanges.size > 0) {
    const contactIds = [...zillowChanges.keys()];
    const matchedProps = await sbSelect(
      "properties",
      `select=id,property_id,listing_url&property_id=in.(${contactIds.map((i) => `"${i}"`).join(",")})`,
    );
    for (const p of matchedProps as Array<{ id: string; property_id: string; listing_url: string | null }>) {
      const newUrl = zillowChanges.get(p.property_id);
      if (newUrl && newUrl !== p.listing_url) {
        await sbPatchById("properties", p.id, { listing_url: newUrl });
        zillowSynced++;
      }
    }
  }

  return {
    count: events.length,
    changed,
    pages,
    hitBudget,
    uniqueIds: seenIds.size,
    zillowChangedContacts: zillowChanges.size,
    zillowSynced,
  };
}

async function pollConversations(startedAt: number) {
  const events: Record<string, unknown>[] = [];
  const stateUpserts: Record<string, unknown>[] = [];

  const data = await ghlGet(`/conversations/search?locationId=${GHL_LOCATION_ID}&limit=100`);
  const convos: Array<Record<string, unknown>> = data.conversations ?? [];
  if (convos.length === 0) return { count: 0, scanned: 0, skipped: 0, deferred: 0, ranOutOfTime: false, totalConvos: 0 };

  // Only the state for the conversations in this batch -- it used to pull the
  // whole table (limit 10000) on every run.
  const ids = convos.map((c) => c.id as string);
  const allKnown = await sbSelect(
    "ghl_conversation_state",
    `select=conversation_id,last_message_id,last_message_at&conversation_id=in.(${ids.map((i) => `"${i}"`).join(",")})`,
  );
  const knownById = new Map(
    allKnown.map((k: Record<string, unknown>) => [k.conversation_id, k]),
  );

  let scanned = 0;
  let skipped = 0;
  let deferred = 0;
  let ranOutOfTime = false;

  for (const convo of convos) {
    if (Date.now() - startedAt > CONVO_SCAN_BUDGET_MS) {
      ranOutOfTime = true;
      break;
    }

    const convoId = convo.id as string;
    const prev = knownById.get(convoId) as
      | { last_message_id?: string; last_message_at?: string }
      | undefined;

    const convoLastMsg = convo.dateUpdated ?? convo.lastMessageDate;
    if (prev?.last_message_at && convoLastMsg) {
      const prevMs = new Date(prev.last_message_at as string).getTime();
      const nowMs = typeof convoLastMsg === "number"
        ? convoLastMsg
        : new Date(convoLastMsg as string).getTime();
      if (!Number.isNaN(prevMs) && !Number.isNaN(nowMs) && nowMs <= prevMs) {
        skipped++;
        continue;
      }
    }

    const msgData = await ghlGet(`/conversations/${convoId}/messages?limit=20`);
    const msgs: Array<Record<string, unknown>> = msgData.messages?.messages ?? msgData.messages ?? [];
    scanned++;
    if (!Array.isArray(msgs) || msgs.length === 0) continue;

    // Messages come newest first; take everything newer than what we saw last.
    const fresh: Array<Record<string, unknown>> = [];
    for (const m of msgs) {
      if ((m.id as string) === prev?.last_message_id) break;
      fresh.push(m);
    }
    // A call still ringing has no duration yet. Leave the whole conversation
    // unseen this run so it's re-read once the call has finished.
    if (fresh.some(callStillInProgress)) {
      deferred++;
      continue;
    }

    for (const m of fresh) {
      const call = callMeta(m);
      events.push({
        event_type: (m.direction === "inbound" ? "InboundMessage" : "OutboundMessage"),
        occurred_at: m.dateAdded ?? null,
        contact_id: (convo.contactId as string) ?? (m.contactId as string) ?? null,
        message_type: m.messageType ?? m.type ?? null,
        direction: m.direction ?? null,
        call_duration_secs: typeof call?.duration === "number" ? call.duration : null,
        raw: m,
      });
    }

    const newestSeenId = msgs[0]?.id as string | undefined;
    if (newestSeenId) {
      stateUpserts.push({
        conversation_id: convoId,
        last_message_id: newestSeenId,
        last_message_at: convoLastMsg
          ? (typeof convoLastMsg === "number"
            ? new Date(convoLastMsg).toISOString()
            : new Date(convoLastMsg as string).toISOString())
          : new Date().toISOString(),
        updated_at: new Date().toISOString(),
      });
    }
  }

  await sbInsert("ghl_events", events);
  await sbUpsert("ghl_conversation_state", stateUpserts, "conversation_id");
  return { count: events.length, scanned, skipped, deferred, ranOutOfTime, totalConvos: convos.length };
}

// One-off repair (?stage=repair): re-reads calls stored while still ringing
// and fills in their real duration and final status. Not run on the schedule.
async function repairRingingCalls(startedAt: number) {
  const rows: Array<{ id: string; msg_id: string; occurred_at: string }> = await sbSelect(
    "ghl_events",
    "select=id,msg_id:raw->>id,occurred_at&message_type=eq.TYPE_CALL" +
      "&raw->meta->call->>status=in.(ringing,in-progress,initiated,queued)&order=occurred_at.desc&limit=400",
  );
  let fixed = 0, stillOpen = 0, failed = 0, ranOutOfTime = false;
  const dates = new Set<string>();
  for (const r of rows) {
    if (Date.now() - startedAt > REPAIR_BUDGET_MS) { ranOutOfTime = true; break; }
    if (!r.msg_id) { failed++; continue; }
    try {
      const data = await ghlGet(`/conversations/messages/${r.msg_id}`);
      const m = (data.message ?? data) as Record<string, unknown>;
      const call = callMeta(m);
      const status = String(call?.status ?? m.status ?? "").toLowerCase();
      if (IN_PROGRESS_CALL.has(status) || !status) { stillOpen++; continue; }
      await sbPatchById("ghl_events", r.id, {
        call_duration_secs: typeof call?.duration === "number" ? call.duration : null,
        raw: m,
      });
      fixed++;
      dates.add(new Intl.DateTimeFormat("en-CA", { timeZone: TIMEZONE }).format(new Date(r.occurred_at)));
    } catch (_err) {
      failed++;
    }
  }
  return { candidates: rows.length, fixed, stillOpen, failed, ranOutOfTime, datesTouched: [...dates].sort() };
}

async function runRollup(dateStr: string) {
  await sbRpc("refresh_ghl_kpis", { target_date: dateStr });
  await sbRpc("refresh_sc_process_kpis", { target_date: dateStr });
}

function todayInTimezone(tz: string): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone: tz }).format(new Date());
}

Deno.serve(async (req: Request) => {
  const url = new URL(req.url);
  const secretHeader = req.headers.get("x-webhook-secret");
  const secretQs = url.searchParams.get("secret");
  if (!ROLLUP_SECRET || (secretHeader !== ROLLUP_SECRET && secretQs !== ROLLUP_SECRET)) {
    return new Response("Unauthorized", { status: 401 });
  }
  if (!GHL_TOKEN || !GHL_LOCATION_ID || !SUPABASE_URL || !SERVICE_ROLE_KEY) {
    return new Response("Missing required env/secrets", { status: 500 });
  }

  const startedAt = Date.now();
  const result: Record<string, unknown> = { ok: true };

  const stage = url.searchParams.get("stage");
  const runAll = !stage;
  result.stage = stage ?? "all";

  if (stage === "repair") {
    try {
      result.repair = await repairRingingCalls(startedAt);
    } catch (err) {
      result.ok = false;
      result.repairError = String(err);
    }
    result.elapsedMs = Date.now() - startedAt;
    return new Response(JSON.stringify(result), { status: 200, headers: { "content-type": "application/json" } });
  }

  if (runAll || stage === "opportunities") {
    try {
      result.opportunities = await pollOpportunities(startedAt);
    } catch (err) {
      result.oppError = String(err);
    }
  }

  if (runAll || stage === "contacts") {
    try {
      result.smsReplyAtField = await resolveSmsReplyAtField();
    } catch (err) {
      result.smsReplyAtField = { id: FIELD_SMS_REPLY_AT, source: "fallback", error: String(err) };
    }
    try {
      result.contacts = await pollContacts(startedAt);
    } catch (err) {
      result.contactError = String(err);
    }
  }

  if (runAll || stage === "conversations") {
    try {
      result.conversations = await pollConversations(startedAt);
    } catch (err) {
      result.convoError = String(err);
    }
  }

  const today = todayInTimezone(TIMEZONE);
  const y = new Date();
  y.setDate(y.getDate() - 1);
  const yesterdayStr = new Intl.DateTimeFormat("en-CA", { timeZone: TIMEZONE }).format(y);

  if (runAll || stage === "rollup") {
    try {
      await runRollup(today);
      await runRollup(yesterdayStr);
      result.rolledUp = [today, yesterdayStr];
    } catch (err) {
      result.ok = false;
      result.rollupError = String(err);
    }
  }

  result.elapsedMs = Date.now() - startedAt;

  return new Response(JSON.stringify(result), {
    status: 200,
    headers: { "content-type": "application/json" },
  });
});
