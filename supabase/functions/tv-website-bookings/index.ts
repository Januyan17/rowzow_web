// tv-website-bookings — public, read-only feed of CONFIRMED website bookings
// for the Rowzow TV board. The board shows confirmed bookings only.
//
// Why an Edge Function: the rowzow.com admin API key can also edit and delete
// bookings, so it must never reach the browser. It lives only in this
// function's secrets (WEBSITE_API_BASE_URL, WEBSITE_ADMIN_API_KEY), and this
// function only ever sends GET to the website API.
//
// When staff confirm a website booking in the mobile app, the app also copies
// it into public.bookings (status 'confirmed'), so it already shows through
// tv_upcoming_bookings(). Every confirmed website booking that already has a
// public.bookings row is therefore dropped here; what remains is the gap — a
// booking confirmed on rowzow.com that never reached the app.
//
// SAFETY: the response carries only the PublicBooking fields (see logic.ts),
// and customer_name is always null. Never return or log a phone, name, id or
// userId.

import { createClient } from "npm:@supabase/supabase-js@2";
import {
  buildResponse,
  type Diagnostics,
  extractList,
  newDiagnostics,
  normalizeWebsiteRows,
  type PublicBooking,
  WINDOW_FUTURE_MS,
  WINDOW_PAST_MS,
} from "./logic.ts";

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
};

const WEBSITE_TIMEOUT_MS = 8_000;
const CACHE_MS = 30_000;

/**
 * The finished response is cached too, so a flood of calls to this public
 * endpoint costs at most one website call and one database query per
 * instance every 20 s. A new booking therefore shows within ~20 s (the board
 * polls every 60 s anyway). Errors are never cached.
 */
const RESPONSE_CACHE_MS = 20_000;
let responseCache: { at: number; body: PublicBooking[] } | null = null;
let responseInflight: Promise<Response> | null = null;
const DAY_MS = 24 * 60 * 60 * 1000;

// Website API response cache (per function instance). The public.bookings
// duplicate check is NOT cached: it runs on every request.
let cache: { at: number; rows: unknown[] } | null = null;
let inflight: Promise<unknown[]> | null = null;

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...CORS_HEADERS,
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    },
  });
}

async function fetchWebsiteRows(baseUrl: string, apiKey: string) {
  const url = `${baseUrl.replace(/\/+$/, "")}/api/bookings/admin`;
  const res = await fetch(url, {
    method: "GET", // read-only: never anything but GET
    headers: { "x-api-key": apiKey, Accept: "application/json" },
    signal: AbortSignal.timeout(WEBSITE_TIMEOUT_MS),
  });
  if (!res.ok) throw new Error(`website api status ${res.status}`);
  const list = extractList(await res.json());
  if (!list) throw new Error("website api returned an unexpected shape");
  return list;
}

async function getWebsiteRows(baseUrl: string, apiKey: string) {
  if (cache && Date.now() - cache.at < CACHE_MS) return cache.rows;
  // Concurrent requests share one upstream call.
  inflight ??= fetchWebsiteRows(baseUrl, apiKey)
    .then((rows) => {
      cache = { at: Date.now(), rows };
      return rows;
    })
    .finally(() => {
      inflight = null;
    });
  return await inflight;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: CORS_HEADERS });
  }
  if (req.method !== "GET" && req.method !== "POST") {
    return json({ error: "Method not allowed" }, 405);
  }

  if (responseCache && Date.now() - responseCache.at < RESPONSE_CACHE_MS) {
    return json(responseCache.body);
  }
  // Concurrent requests share one computation instead of each querying.
  responseInflight ??= compute().finally(() => {
    responseInflight = null;
  });
  // A Response body can be read once, so each caller gets its own copy.
  return (await responseInflight).clone();
});

async function compute(): Promise<Response> {
  const baseUrl = Deno.env.get("WEBSITE_API_BASE_URL") ?? "";
  const apiKey = Deno.env.get("WEBSITE_ADMIN_API_KEY") ?? "";
  const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  if (!baseUrl || !apiKey || !supabaseUrl || !serviceKey) {
    console.error("tv-website-bookings: missing configuration");
    return json({ error: "Website bookings are unavailable" }, 503);
  }

  let rows: unknown[];
  try {
    rows = await getWebsiteRows(baseUrl, apiKey);
  } catch (e) {
    // Message only: never the response body, which carries customer data.
    console.error(
      "tv-website-bookings: website api failed:",
      e instanceof Error ? e.message : "unknown error",
    );
    return json({ error: "Website bookings are unavailable" }, 502);
  }

  const now = new Date();
  const diag = newDiagnostics();
  const candidates = normalizeWebsiteRows(rows, now, diag);
  if (candidates.length === 0) {
    logDiagnostics(diag, 0, 0);
    responseCache = { at: Date.now(), body: [] };
    return json([]);
  }

  // Normal bookings that may already cover these website bookings. The
  // window is widened by a day each side, because a compound booking's line
  // can start at a different time than its booking_time.
  const supabase = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: existing, error } = await supabase
    .from("bookings")
    .select("booking_time, service_type, service_payload, customers(phone)")
    // Only rows the board will actually show (confirmed) or that have already
    // become a session (converted). A PENDING app copy is hidden by
    // tv_upcoming_bookings(), so matching against it would hide the booking
    // from both feeds.
    .in("status", ["confirmed", "converted"])
    .gte(
      "booking_time",
      new Date(now.getTime() - WINDOW_PAST_MS - DAY_MS).toISOString(),
    )
    .lt(
      "booking_time",
      new Date(now.getTime() + WINDOW_FUTURE_MS + DAY_MS).toISOString(),
    );

  if (error) {
    console.error("tv-website-bookings: duplicate check failed:", error.code);
    return json({ error: "Website bookings are unavailable" }, 503);
  }

  const result = buildResponse(candidates, existing ?? []);
  logDiagnostics(diag, candidates.length - result.length, result.length);
  responseCache = { at: Date.now(), body: result };
  return json(result);
}

/**
 * One line per request in the function's (private) logs, explaining why
 * website rows were or were not shown. Counts and digit-masked format shapes
 * only — never a name, phone, id or raw value.
 */
function logDiagnostics(
  diag: Diagnostics,
  alreadyInApp: number,
  returned: number,
) {
  console.log(
    "tv-website-bookings:",
    JSON.stringify({ ...diag, alreadyInApp, returned }),
  );
}
