// Run: deno test supabase/functions/tv-website-bookings/
import { assertEquals, assertStrictEquals } from "jsr:@std/assert@1";
import {
  buildResponse,
  colomboToUtc,
  existingBookingKeys,
  extractList,
  mapActivity,
  newDiagnostics,
  normalizeWebsiteRows,
  phoneKey,
  plannedMinutes,
} from "./logic.ts";

// 2026-12-20 08:00 Colombo == 02:30 UTC.
const NOW = new Date("2026-12-20T02:30:00Z");

function row(over: Record<string, unknown> = {}) {
  return {
    id: "w1",
    name: "Januyan Sivakumar",
    phone: "+94 77 123 4567",
    userId: "u1",
    date: "2026-12-20",
    startTime: "18:30",
    endTime: "20:00",
    activityType: "PS5",
    status: "confirmed",
    createdAt: "2026-12-19T10:00:00Z",
    ...over,
  };
}

Deno.test("Colombo wall time converts to UTC (+05:30)", () => {
  assertEquals(
    colomboToUtc("2026-12-20", "18:30")?.toISOString(),
    "2026-12-20T13:00:00.000Z",
  );
  // Early morning lands on the previous UTC day.
  assertEquals(
    colomboToUtc("2026-12-20", "02:00")?.toISOString(),
    "2026-12-19T20:30:00.000Z",
  );
});

Deno.test("accepts the same date/time shapes as the mobile app", () => {
  const want = "2026-12-20T13:00:00.000Z"; // 18:30 Colombo
  for (
    const [date, time] of [
      ["2026-12-20", "18:30"],
      ["2026-12-20", "18:30:00"],
      ["2026-12-20T00:00:00.000Z", "18:30"],
      ["2026-12-20 00:00:00", "18:30"],
      ["2026-12-20", "6:30 PM"],
      ["2026-12-20", "06:30pm"],
      ["2026-12-20", "6:30 p.m."],
    ]
  ) {
    assertEquals(
      colomboToUtc(date, time)?.toISOString(),
      want,
      `${date} ${time}`,
    );
  }
  assertEquals(
    colomboToUtc("2026-12-20", "12:15 AM")?.toISOString(),
    "2026-12-19T18:45:00.000Z",
  );
  assertEquals(
    colomboToUtc("2026-12-20", "12:15 PM")?.toISOString(),
    "2026-12-20T06:45:00.000Z",
  );
  assertStrictEquals(colomboToUtc("2026-12-20", "13:00 PM"), null);
});

Deno.test("diagnostics explain drops without leaking values", () => {
  const diag = newDiagnostics();
  normalizeWebsiteRows(
    [
      row(),
      row({ status: "pending" }),
      row({ date: "18/12/2026" }),
      row({ date: "2027-06-01" }),
      row({ id: "dup" }),
    ],
    NOW,
    diag,
  );
  assertEquals(diag.received, 5);
  assertEquals(diag.byStatus, { confirmed: 4, pending: 1 });
  assertEquals(diag.invalidDateTime, 1);
  assertEquals(diag.outsideWindow, 1);
  assertEquals(diag.duplicates, 1);
  assertEquals(diag.dateShapes, ["99/99/9999"]);
  const text = JSON.stringify(diag);
  for (const secret of ["4567", "Sivakumar", "Januyan", "u1", "w1"]) {
    assertStrictEquals(text.includes(secret), false, secret);
  }
});

Deno.test("invalid dates and times are rejected", () => {
  assertStrictEquals(colomboToUtc("2026-02-30", "10:00"), null);
  assertStrictEquals(colomboToUtc("2026-12-20", "24:00"), null);
  assertStrictEquals(colomboToUtc("2026-12-20", "10:60"), null);
  assertStrictEquals(colomboToUtc("20-12-2026", "10:00"), null);
  assertEquals(
    colomboToUtc("2026-12-20", "6:30")?.toISOString(),
    colomboToUtc("2026-12-20", "06:30")?.toISOString(),
  );
  assertStrictEquals(colomboToUtc(null, "10:00"), null);
  assertStrictEquals(colomboToUtc("2026-12-20", ""), null);
});

Deno.test("an end at or before the start runs past midnight", () => {
  assertStrictEquals(plannedMinutes("2026-12-20", "18:30", "20:00"), 90);
  assertStrictEquals(plannedMinutes("2026-12-20", "23:00", "01:00"), 120);
  assertStrictEquals(plannedMinutes("2026-12-20", "22:00", "22:00"), 1440);
  assertStrictEquals(plannedMinutes("2026-12-20", "22:00", "bad"), null);
});

Deno.test("activity types map case-insensitively", () => {
  assertStrictEquals(mapActivity("Mini Theatre"), "theatre");
  assertStrictEquals(mapActivity("THEATER"), "theatre");
  assertStrictEquals(mapActivity("VR"), "vr");
  assertStrictEquals(mapActivity("Racing Simulator"), "simulator");
  assertStrictEquals(mapActivity("ps5 pair"), "ps5");
  assertStrictEquals(mapActivity("PS5"), "ps5");
  assertStrictEquals(mapActivity(undefined), "ps5");
});

Deno.test("phone keys use the last 9 digits", () => {
  assertStrictEquals(phoneKey("+94 77 123 4567"), "771234567");
  assertStrictEquals(phoneKey("0771234567"), "771234567");
  assertStrictEquals(phoneKey(""), "");
});

Deno.test("list is found bare or under a wrapper key", () => {
  assertEquals(extractList([1]), [1]);
  assertEquals(extractList({ data: [1] }), [1]);
  assertEquals(extractList({ results: [2] }), [2]);
  assertStrictEquals(extractList({ nope: 1 }), null);
});

Deno.test("only confirmed, valid, in-window rows survive", () => {
  const out = normalizeWebsiteRows([
    row(),
    row({ status: "pending" }),
    row({ status: "cancelled" }),
    row({ date: "2026-13-01" }),
    row({ date: "2026-12-20", startTime: "07:00" }), // 1h30 ago: too old
    row({ date: "2026-12-20", startTime: "07:45" }), // 15 min ago: kept
    row({ date: "2026-12-28" }), // > 7 days ahead
    "garbage",
  ], NOW);
  assertEquals(out.map((c) => c.startsAt.toISOString()), [
    "2026-12-20T13:00:00.000Z",
    "2026-12-20T02:15:00.000Z",
  ]);
});

Deno.test("duplicate website rows are merged", () => {
  const out = normalizeWebsiteRows([
    row({ id: "a" }),
    row({ id: "b", phone: "0771234567", activityType: "ps5" }), // same booking
    row({ id: "c", phone: "0779999999" }), // different customer
    row({ id: "d", phone: "", userId: "x", name: "A" }),
    row({ id: "e", phone: "", userId: "y", name: "B" }), // not merged with d
  ], NOW);
  assertStrictEquals(out.length, 4);
});

Deno.test("bookings already in public.bookings are dropped", () => {
  const candidates = normalizeWebsiteRows([
    row(), // PS5 18:30 -> matched by a single-service row below
    row({ activityType: "VR", phone: "0712222222" }), // matched by a line
    row({ activityType: "Mini Theatre", phone: "0713333333" }), // not matched
  ], NOW);
  const existing = [
    {
      booking_time: "2026-12-20T13:00:00+00:00",
      service_type: "ps5",
      service_payload: {},
      customers: { phone: "0771234567" },
    },
    {
      booking_time: "2026-12-20T10:00:00+00:00",
      service_type: "multi",
      service_payload: {
        booking_lines: [
          { type: "ps5", start_at: null },
          { type: "vr", start_at: "2026-12-20T13:00:00.000Z" },
        ],
      },
      customers: [{ phone: "+94712222222" }],
    },
    // Same phone and time as the theatre booking, but a different service.
    {
      booking_time: "2026-12-20T13:00:00+00:00",
      service_type: "ps5",
      service_payload: null,
      customers: { phone: "0713333333" },
    },
  ];
  const out = buildResponse(candidates, existing);
  assertEquals(out.map((b) => b.service_type), ["theatre"]);
});

Deno.test("a compound line without start_at falls back to booking_time", () => {
  const keys = existingBookingKeys([{
    booking_time: "2026-12-20T13:00:00Z",
    service_type: "multi",
    service_payload: { booking_lines: [{ type: "simulator" }] },
    customers: { phone: "0771234567" },
  }]);
  const minute = Math.floor(Date.parse("2026-12-20T13:00:00Z") / 60000);
  assertEquals([...keys], [`771234567|simulator|${minute}`]);
});

Deno.test("response carries only the public fields, soonest first", () => {
  const out = buildResponse(
    normalizeWebsiteRows([
      row({ startTime: "20:00", endTime: "21:00" }),
      row({ startTime: "10:00", endTime: "11:30", phone: "0711111111" }),
    ], NOW),
    [],
  );
  assertEquals(out, [
    {
      service_type: "ps5",
      starts_at: "2026-12-20T04:30:00.000Z",
      planned_duration_minutes: 90,
      ps5_station_indices: [],
      ps5_units: 1,
      status: "confirmed",
      customer_name: null,
    },
    {
      service_type: "ps5",
      starts_at: "2026-12-20T14:30:00.000Z",
      planned_duration_minutes: 60,
      ps5_station_indices: [],
      ps5_units: 1,
      status: "confirmed",
      customer_name: null,
    },
  ]);
  const text = JSON.stringify(out);
  for (const secret of ["4567", "Januyan", "Sivakumar", "u1", "w1"]) {
    assertStrictEquals(text.includes(secret), false, secret);
  }
});
