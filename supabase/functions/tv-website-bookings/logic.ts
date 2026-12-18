// Pure logic for the `tv-website-bookings` Edge Function.
//
// No network, no secrets, no Deno APIs — so every rule here can be unit
// tested (see logic_test.ts).
//
// SAFETY: the board is public. Phone numbers, full names, ids and userIds are
// read here ONLY to filter and de-duplicate; they never appear in a
// PublicBooking and must never be logged.

export type ServiceType = "ps5" | "vr" | "simulator" | "theatre";

/** Exactly what the browser receives. Mirrors tv_upcoming_bookings(). */
export interface PublicBooking {
  service_type: ServiceType;
  starts_at: string; // UTC ISO-8601
  planned_duration_minutes: number | null;
  ps5_station_indices: number[];
  ps5_units: number;
  status: "confirmed";
  /** Always null: no customer name is ever published. */
  customer_name: null;
}

/** A website booking after parsing. Holds private fields: never return it. */
export interface Candidate {
  phone9: string;
  serviceType: ServiceType;
  startsAt: Date;
  plannedMinutes: number | null;
}

/** Sri Lanka has no DST: Asia/Colombo is always UTC+05:30. */
export const COLOMBO_OFFSET_MINUTES = 330;

/** Same window as tv_upcoming_bookings(). */
export const WINDOW_PAST_MS = 30 * 60 * 1000;
export const WINDOW_FUTURE_MS = 7 * 24 * 60 * 60 * 1000;

const MINUTE_MS = 60 * 1000;
const DAY_MS = 24 * 60 * MINUTE_MS;

/**
 * "2026-12-20" + "18:30" in Colombo time -> the UTC instant. Done by hand
 * rather than with the runtime's local zone, because the Edge runtime is UTC.
 *
 * Accepts the same shapes the mobile app does (WebsiteBooking._combine):
 *  * date: "2026-12-20", or an ISO datetime such as
 *    "2026-12-20T00:00:00.000Z" — only the calendar part is used;
 *  * time: anything starting "H:MM" — "18:30", "18:30:00", "6:30 PM".
 *    An AM/PM suffix is honoured.
 * Returns null for anything that is not a real calendar date / clock time.
 */
export function colomboToUtc(date: unknown, time: unknown): Date | null {
  if (date == null || time == null) return null;
  const d = /^(\d{4})-(\d{2})-(\d{2})(?:$|[T\s])/.exec(String(date).trim());
  const timeText = String(time).trim();
  const t = /^(\d{1,2}):(\d{2})(?::\d{2}(?:\.\d+)?)?\s*([AaPp]\.?[Mm]\.?)?$/
    .exec(timeText);
  if (!d || !t) return null;
  const [y, mo, da] = [Number(d[1]), Number(d[2]), Number(d[3])];
  let h = Number(t[1]);
  const mi = Number(t[2]);
  const meridiem = t[3]?.[0].toLowerCase();
  if (meridiem) {
    if (h < 1 || h > 12) return null;
    if (meridiem === "p" && h !== 12) h += 12;
    if (meridiem === "a" && h === 12) h = 0;
  }
  if (h > 23 || mi > 59) return null;
  const wall = Date.UTC(y, mo - 1, da, h, mi);
  const check = new Date(wall);
  // Rejects 2026-02-30 and friends, which Date.UTC would silently roll over.
  if (
    check.getUTCFullYear() !== y ||
    check.getUTCMonth() !== mo - 1 ||
    check.getUTCDate() !== da
  ) {
    return null;
  }
  return new Date(wall - COLOMBO_OFFSET_MINUTES * MINUTE_MS);
}

/**
 * Planned length in minutes. An end at or before the start means the
 * booking runs past midnight into the next day. null when unknown.
 */
export function plannedMinutes(
  date: unknown,
  startTime: unknown,
  endTime: unknown,
): number | null {
  const start = colomboToUtc(date, startTime);
  const end = colomboToUtc(date, endTime);
  if (!start || !end) return null;
  let ms = end.getTime() - start.getTime();
  if (ms <= 0) ms += DAY_MS;
  const minutes = Math.round(ms / MINUTE_MS);
  return minutes > 0 ? minutes : null;
}

export function mapActivity(activity: unknown): ServiceType {
  const a = String(activity ?? "").toLowerCase();
  if (a.includes("theat")) return "theatre";
  if (a.includes("vr")) return "vr";
  if (a.includes("sim")) return "simulator";
  return "ps5";
}

/** Last 9 digits, so "+94 77 123 4567" and "0771234567" match. */
export function phoneKey(phone: unknown): string {
  const digits = String(phone ?? "").replace(/\D/g, "");
  return digits.length > 9 ? digits.slice(-9) : digits;
}

/** The API returns a bare list, or one under bookings/data/items/results. */
export function extractList(json: unknown): unknown[] | null {
  if (Array.isArray(json)) return json;
  if (json && typeof json === "object") {
    const o = json as Record<string, unknown>;
    for (const k of ["bookings", "data", "items", "results"]) {
      if (Array.isArray(o[k])) return o[k] as unknown[];
    }
  }
  return null;
}

/**
 * Website rows -> confirmed, valid, in-window, de-duplicated candidates.
 * Duplicates share phone (last 9 digits), date, startTime, endTime and
 * activityType. A row with no phone falls back to userId, then name, so two
 * different phone-less customers are not merged into one.
 */
/**
 * Why rows were dropped — counts and format SHAPES only (digits masked), so
 * it is safe to log. Never put a name, phone, id or raw value in here.
 */
export interface Diagnostics {
  received: number;
  byStatus: Record<string, number>;
  invalidDateTime: number;
  outsideWindow: number;
  duplicates: number;
  dateShapes: string[];
  timeShapes: string[];
}

export function newDiagnostics(): Diagnostics {
  return {
    received: 0,
    byStatus: {},
    invalidDateTime: 0,
    outsideWindow: 0,
    duplicates: 0,
    dateShapes: [],
    timeShapes: [],
  };
}

/** "2026-12-20T00:00:00Z" -> "9999-99-99T99:99:99Z"; letters kept, capped. */
function shapeOf(value: unknown): string {
  return String(value ?? "<none>").replace(/\d/g, "9").slice(0, 32);
}

function noteShape(list: string[], value: unknown) {
  const shape = shapeOf(value);
  if (list.length < 5 && !list.includes(shape)) list.push(shape);
}

export function normalizeWebsiteRows(
  rows: unknown[],
  now: Date,
  diag: Diagnostics = newDiagnostics(),
): Candidate[] {
  const from = now.getTime() - WINDOW_PAST_MS;
  const to = now.getTime() + WINDOW_FUTURE_MS;
  const seen = new Set<string>();
  const out: Candidate[] = [];

  for (const raw of rows) {
    if (!raw || typeof raw !== "object") continue;
    const r = raw as Record<string, unknown>;
    diag.received++;
    const status = String(r.status ?? "").trim().toLowerCase();
    // Status words are a fixed vocabulary, safe to count; anything odd is
    // bucketed rather than echoed.
    const statusKey = /^[a-z_]{1,20}$/.test(status) ? status : "<other>";
    diag.byStatus[statusKey] = (diag.byStatus[statusKey] ?? 0) + 1;
    if (status !== "confirmed") continue;

    const startsAt = colomboToUtc(r.date, r.startTime);
    if (!startsAt) {
      diag.invalidDateTime++;
      noteShape(diag.dateShapes, r.date);
      noteShape(diag.timeShapes, r.startTime);
      continue;
    }
    const t = startsAt.getTime();
    if (t < from || t >= to) {
      diag.outsideWindow++;
      continue;
    }

    const phone9 = phoneKey(r.phone);
    const who = phone9
      ? `p:${phone9}`
      : String(r.userId ?? "").trim()
      ? `u:${String(r.userId).trim()}`
      : `n:${String(r.name ?? "").trim().toLowerCase()}`;
    const key = [
      who,
      startsAt.toISOString(),
      String(r.endTime ?? "").trim(),
      String(r.activityType ?? "").trim().toLowerCase(),
    ].join("|");
    if (seen.has(key)) {
      diag.duplicates++;
      continue;
    }
    seen.add(key);

    out.push({
      phone9,
      serviceType: mapActivity(r.activityType),
      startsAt,
      plannedMinutes: plannedMinutes(r.date, r.startTime, r.endTime),
    });
  }
  return out;
}

const minuteOf = (ms: number) => Math.floor(ms / MINUTE_MS);
const matchKey = (phone9: string, service: string, ms: number) =>
  `${phone9}|${service}|${minuteOf(ms)}`;

/**
 * Keys for every claim an existing public.bookings row makes: one per
 * booking_lines entry (its type and start_at, falling back to booking_time),
 * or the row's own service_type and booking_time when it has no lines.
 * Rows are expected to be pre-filtered to confirmed/converted.
 */
export function existingBookingKeys(rows: unknown[]): Set<string> {
  const keys = new Set<string>();
  for (const raw of rows) {
    if (!raw || typeof raw !== "object") continue;
    const r = raw as Record<string, unknown>;
    const cust = Array.isArray(r.customers) ? r.customers[0] : r.customers;
    const phone9 = phoneKey(
      cust && typeof cust === "object"
        ? (cust as Record<string, unknown>).phone
        : null,
    );
    if (!phone9) continue;
    const bookingMs = Date.parse(String(r.booking_time ?? ""));

    const payload = r.service_payload as Record<string, unknown> | null;
    const lines = payload && Array.isArray(payload.booking_lines)
      ? payload.booking_lines
      : null;

    if (lines && lines.length > 0) {
      for (const l of lines) {
        if (!l || typeof l !== "object") continue;
        const line = l as Record<string, unknown>;
        const lineMs = line.start_at ? Date.parse(String(line.start_at)) : NaN;
        const ms = Number.isNaN(lineMs) ? bookingMs : lineMs;
        if (Number.isNaN(ms)) continue;
        keys.add(matchKey(phone9, mapActivity(line.type ?? "ps5"), ms));
      }
    } else if (!Number.isNaN(bookingMs)) {
      keys.add(matchKey(phone9, mapActivity(r.service_type), bookingMs));
    }
  }
  return keys;
}

/** Drops website bookings staff have already entered as normal bookings. */
export function dropExisting(
  candidates: Candidate[],
  existing: Set<string>,
): Candidate[] {
  return candidates.filter((c) =>
    !c.phone9 ||
    !existing.has(matchKey(c.phone9, c.serviceType, c.startsAt.getTime()))
  );
}

/** The only shape that leaves the function. */
export function toPublic(c: Candidate): PublicBooking {
  return {
    service_type: c.serviceType,
    starts_at: c.startsAt.toISOString(),
    planned_duration_minutes: c.plannedMinutes,
    ps5_station_indices: [],
    ps5_units: 1,
    status: "confirmed",
    customer_name: null,
  };
}

export function buildResponse(
  candidates: Candidate[],
  existingRows: unknown[],
): PublicBooking[] {
  return dropExisting(candidates, existingBookingKeys(existingRows))
    .sort((a, b) => a.startsAt.getTime() - b.startsAt.getTime())
    .map(toPublic);
}
