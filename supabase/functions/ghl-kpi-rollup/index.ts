// ghl-kpi-rollup
//
// Calls refresh_ghl_kpis() for "yesterday" — the day is only complete
// once it's over, so this is meant to run early each morning, after
// midnight has passed in your timezone. All the actual KPI logic
// lives in that SQL function (see ghl-events-schema.sql); this
// function is just the trigger that calls it on a schedule.
//
// Deploy:
//   supabase functions deploy ghl-kpi-rollup --no-verify-jwt
//   supabase secrets set ROLLUP_SECRET=<a long random string>
//   supabase secrets set ROLLUP_TIMEZONE=America/Chicago   # optional, defaults below
//
// Schedule it with Supabase's cron (pg_cron calling this function via
// pg_net), or with any external scheduler (cron-job.org, GitHub
// Actions on a schedule, etc.) hitting:
//   POST https://<project-ref>.supabase.co/functions/v1/ghl-kpi-rollup?secret=<ROLLUP_SECRET>
// once a day, a few hours after midnight to be safe.
//
// Also accepts an explicit ?date=YYYY-MM-DD to (re)run a specific day
// by hand — useful for backfilling once historical webhook events
// have accumulated, or for re-running a day after fixing a mapping
// bug in refresh_ghl_kpis().

const ROLLUP_SECRET = Deno.env.get("ROLLUP_SECRET");
const TIMEZONE = Deno.env.get("ROLLUP_TIMEZONE") || "America/Chicago";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL");
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");

function yesterdayInTimezone(tz: string): string {
  const now = new Date();
  const y = new Date(now.getTime() - 24 * 60 * 60 * 1000);
  return new Intl.DateTimeFormat("en-CA", { timeZone: tz }).format(y);
}

Deno.serve(async (req: Request) => {
  const url = new URL(req.url);
  const secretHeader = req.headers.get("x-webhook-secret");
  const secretQs = url.searchParams.get("secret");
  if (!ROLLUP_SECRET || (secretHeader !== ROLLUP_SECRET && secretQs !== ROLLUP_SECRET)) {
    return new Response("Unauthorized", { status: 401 });
  }
  if (!SUPABASE_URL || !SERVICE_ROLE_KEY) {
    return new Response("Supabase env not configured", { status: 500 });
  }

  const targetDate = url.searchParams.get("date") || yesterdayInTimezone(TIMEZONE);

  const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/refresh_ghl_kpis`, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      apikey: SERVICE_ROLE_KEY,
      authorization: `Bearer ${SERVICE_ROLE_KEY}`,
    },
    body: JSON.stringify({ target_date: targetDate }),
  });

  if (!res.ok) {
    const errText = await res.text();
    return new Response(JSON.stringify({ ok: false, targetDate, error: errText }), {
      status: 500,
      headers: { "content-type": "application/json" },
    });
  }

  return new Response(JSON.stringify({ ok: true, targetDate }), {
    status: 200,
    headers: { "content-type": "application/json" },
  });
});
