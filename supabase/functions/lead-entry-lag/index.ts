// lead-entry-lag
//
// Receives one POST per Zap run, from the "Webhooks by Zapier" step
// appended to the existing Smarter Contact -> GHL export zap (step 4,
// after step 3's Code by Zapier step picks out the lead's second message —
// message #1 assumed to be our own outbound opener, message #2 their
// reply). Computes how many hours passed between that message and this
// webhook firing, and adds that to today's running total in kpi_entries
// under the EXISTING metric keys:
//
//   scProcessHrs       — sum of hours-to-CRM-entry for every lead logged today
//   scLeadsProcessed   — how many leads were logged today
//
// This function writes ADDITIVELY (increment_kpi_entry), unlike the
// Activity Log tab's plain-overwrite save. That's fine only because
// nobody hand-types into "Hours processing those leads" / "Smarter
// Contact leads processed" anymore — confirmed 2026-08-11. If that
// ever changes and someone starts entering these by hand again, this
// function's increments and a manual save will silently stomp on each
// other (whichever happens second wins, wrongly) — move this back to
// its own dedicated keys before that happens, don't let both write
// paths share these fields.
//
// Requires a paid Zapier plan: Webhooks by Zapier is a premium action, and
// this Zap is now 4 steps (Free caps at 2). Confirmed 2026-08-11 the team
// is upgrading to Pro rather than reworking this onto GHL's native
// Workflow webhooks, so this stays Zapier-driven.
//
// SECRET STORAGE — NOT a normal Edge Function secret: deployed via the
// Supabase MCP connector, which has no tool for `supabase secrets set`.
// So LEAD_LAG_WEBHOOK_SECRET lives in a locked-down table (app_secrets)
// instead, read here with the service-role key that Supabase injects into
// every Edge Function automatically. app_secrets has RLS enabled and zero
// policies, so it's default-deny for anon/authenticated — only the
// service role (never shipped to the browser) can read it, same
// protection level a real secret would have. If CLI/terminal access to
// `supabase secrets set` becomes available again, this can move back to
// Deno.env.get("LEAD_LAG_WEBHOOK_SECRET") — simpler, one less DB round trip.
//
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are injected automatically by
// the Supabase runtime for every Edge Function — nothing to set for those.
// LEAD_LAG_TIMEZONE is still a normal env var (optional, defaults below) —
// only the webhook secret needed this workaround.
//
// Zapier side (the "Export to GHL" zap, in order):
//   1. Trigger: Smarter Contact "Export Contact Trigger"
//   2. Action:  LeadConnector "Add/Update Contact" (GHL)
//   3. Action:  Code by Zapier -> Run Javascript, picks out message #2's
//               timestamp from step 1's Message History Date list
//   4. Action:  Webhooks by Zapier -> POST
//        URL:     https://yahosblylysopbxgztvg.supabase.co/functions/v1/lead-entry-lag
//        Headers: x-webhook-secret: <the value stored in app_secrets>
//        Payload Type: json  (NOT form — this function only parses JSON)
//        Data:    sms_received_at = <step 3's "Second Message" output>

const TIMEZONE = Deno.env.get("LEAD_LAG_TIMEZONE") || "America/Chicago";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL");
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");

// Anything outside this range almost certainly means the timestamp field
// Zapier sent isn't the one we think it is (wrong field mapped, or a field
// that reflects poll time instead of the real message time). Rather than
// silently poisoning the KPI with a bogus number, we record nothing and
// say so in the response — visible in Zapier's own run history.
const MIN_PLAUSIBLE_HRS = 0;
const MAX_PLAUSIBLE_HRS = 168; // 1 week

function todayInTimezone(tz: string): string {
  // en-CA gives YYYY-MM-DD directly, which is exactly kpi_entries.log_date's format.
  return new Intl.DateTimeFormat("en-CA", { timeZone: tz }).format(new Date());
}

// Cached per isolate — one DB round trip per cold start, not per request.
let cachedSecret: string | null | undefined;
async function getWebhookSecret(): Promise<string | null> {
  if (cachedSecret !== undefined) return cachedSecret;
  if (!SUPABASE_URL || !SERVICE_ROLE_KEY) {
    cachedSecret = null;
    return null;
  }
  const res = await fetch(
    `${SUPABASE_URL}/rest/v1/app_secrets?key=eq.LEAD_LAG_WEBHOOK_SECRET&select=value`,
    {
      headers: {
        apikey: SERVICE_ROLE_KEY,
        authorization: `Bearer ${SERVICE_ROLE_KEY}`,
      },
    },
  );
  if (!res.ok) {
    cachedSecret = null;
    return null;
  }
  const rows = (await res.json()) as Array<{ value: string }>;
  cachedSecret = rows[0]?.value ?? null;
  return cachedSecret;
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") {
    return new Response("Method not allowed", { status: 405 });
  }

  const webhookSecret = await getWebhookSecret();
  if (!webhookSecret) {
    return new Response("LEAD_LAG_WEBHOOK_SECRET not configured", { status: 500 });
  }
  if (req.headers.get("x-webhook-secret") !== webhookSecret) {
    return new Response("Unauthorized", { status: 401 });
  }
  if (!SUPABASE_URL || !SERVICE_ROLE_KEY) {
    return new Response("Supabase env not configured", { status: 500 });
  }

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return new Response("Body must be JSON", { status: 400 });
  }

  // Accept a couple of likely field names in case the mapping in step 4
  // ever changes.
  const rawTimestamp = body.sms_received_at ?? body.secondMessage ?? body.message_date;

  if (!rawTimestamp || typeof rawTimestamp !== "string") {
    return new Response(
      JSON.stringify({ ok: false, error: "Missing a recognizable timestamp field in the payload" }),
      { status: 400, headers: { "content-type": "application/json" } },
    );
  }

  const smsTime = new Date(rawTimestamp);
  if (Number.isNaN(smsTime.getTime())) {
    return new Response(
      JSON.stringify({ ok: false, error: `Could not parse timestamp: ${rawTimestamp}` }),
      { status: 400, headers: { "content-type": "application/json" } },
    );
  }

  const lagHrs = (Date.now() - smsTime.getTime()) / 3_600_000;

  if (lagHrs < MIN_PLAUSIBLE_HRS || lagHrs > MAX_PLAUSIBLE_HRS) {
    return new Response(
      JSON.stringify({
        ok: false,
        error: `Lag of ${lagHrs.toFixed(2)}h is outside the plausible range — not recorded. Check the field mapping in the Zap.`,
      }),
      { status: 200, headers: { "content-type": "application/json" } },
    );
  }

  const logDate = todayInTimezone(TIMEZONE);

  // Additive upsert: two concurrent webhook calls for the same day both land
  // correctly because the increment happens inside the DB, not read-modify-write
  // in this function.
  const upsert = async (metricKey: string, value: number) => {
    const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/increment_kpi_entry`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        apikey: SERVICE_ROLE_KEY,
        authorization: `Bearer ${SERVICE_ROLE_KEY}`,
      },
      body: JSON.stringify({ p_metric_key: metricKey, p_log_date: logDate, p_value: value }),
    });
    if (!res.ok) {
      throw new Error(`increment_kpi_entry(${metricKey}) failed: ${res.status} ${await res.text()}`);
    }
  };

  try {
    await upsert("scProcessHrs", lagHrs);
    await upsert("scLeadsProcessed", 1);
  } catch (err) {
    return new Response(JSON.stringify({ ok: false, error: String(err) }), {
      status: 500,
      headers: { "content-type": "application/json" },
    });
  }

  return new Response(JSON.stringify({ ok: true, logDate, lagHrs }), {
    status: 200,
    headers: { "content-type": "application/json" },
  });
});
