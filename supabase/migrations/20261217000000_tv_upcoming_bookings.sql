-- ============================================================================
-- Public TV board — read-only schedule of upcoming bookings
-- ============================================================================
--
-- WHAT THIS CHANGES
--   Adds `tv_upcoming_bookings()`, an anon-callable feed of CONFIRMED bookings
--   for the next 7 days (pending, cancelled and converted are never shown), and a trigger so the board refreshes when a booking
--   changes. No table grants, RLS policies or table structures are touched.
--   Existing functions (`tv_active_sessions`, `tv_resource_layout`,
--   `tv_board_notify`) are reused as-is, not altered.
--
-- WHY SECURITY DEFINER
--   Same reasoning as `tv_active_sessions()`: the board holds only the anon
--   key, and anon has no grant on `bookings`. This function reads past RLS and
--   hands back a fixed, reviewed column list — nothing else.
--
-- SAFETY: the column list below IS the security boundary. The board is public
-- on the internet and anyone can call this RPC with the anon key.
--   Returned:
--     * service type, start time, planned minutes, PS5 station indices/units
--     * status (always 'confirmed')
--     * customer_name — ALWAYS NULL. A public schedule of who will be at the
--       venue and when is a privacy risk even with a shortened name, so no
--       name leaves the database from this function; the board shows
--       "Reserved". The column is kept so clients keep parsing unchanged.
--   Deliberately NOT returned:
--     * any part of the customer's name
--     * booking id, customer id         — correlatable to PII
--     * phone numbers                   — PII
--     * created_by / created_by_name    — staff identity
--     * advance_payment*, any price     — revenue
--     * the raw `service_payload` blob  — it carries advance payment fields,
--       so only named, non-financial keys are lifted out of it.
--
-- Idempotent and re-runnable. Reversible by dropping the function and trigger.
-- ============================================================================

drop function if exists public.tv_upcoming_bookings();

create function public.tv_upcoming_bookings()
returns table (
  service_type              text,
  starts_at                 timestamptz,
  planned_duration_minutes  int,
  ps5_station_indices       int[],
  ps5_units                 int,
  status                    text,
  customer_name             text
)
language sql
stable
security definer
set search_path = ''
as $$
  with lines as (
    -- Compound bookings: one row per entry in service_payload.booking_lines,
    -- each with its own optional start_at.
    select
      b.status,
      coalesce(l.value->>'type', 'ps5')                                as service_type,
      coalesce(nullif(l.value->>'start_at', '')::timestamptz, b.booking_time) as starts_at,
      l.value                                                          as line
    from public.bookings b
    cross join lateral jsonb_array_elements(
      case
        when jsonb_typeof(b.service_payload->'booking_lines') = 'array'
          then b.service_payload->'booking_lines'
        else '[]'::jsonb
      end
    ) as l(value)
    where b.status = 'confirmed'

    union all

    -- Single-service bookings: the payload's own top-level fields.
    select
      b.status,
      b.service_type,
      b.booking_time,
      coalesce(b.service_payload, '{}'::jsonb)
    from public.bookings b
    where b.status = 'confirmed'
      and jsonb_typeof(b.service_payload->'booking_lines') is distinct from 'array'
  )
  select
    x.service_type,
    x.starts_at,

    -- Planned length, when the booking carries one. VR and simulator are
    -- booked by games, not time, so they come back null (start time only).
    case
      when x.service_type = 'ps5' then
        nullif(greatest(
          coalesce(nullif(x.line->>'ps5_planned_duration_minutes', '')::int, 0),
          coalesce((
            select max(v::int)
            from jsonb_array_elements_text(
              case
                when jsonb_typeof(x.line->'ps5_planned_duration_minutes_by_unit') = 'array'
                  then x.line->'ps5_planned_duration_minutes_by_unit'
                else '[]'::jsonb
              end
            ) as t(v)
            where v ~ '^[0-9]+$'
          ), 0)
        ), 0)
      when x.service_type = 'theatre' then
        nullif(coalesce(nullif(x.line->>'theatre_hours', '')::int, 0), 0) * 60
      else null
    end,

    -- Guard on jsonb_typeof: a JSON scalar here must never error on a public
    -- screen.
    coalesce(
      (
        select array_agg(e::int order by ord)
        from jsonb_array_elements_text(
               case
                 when jsonb_typeof(x.line->'ps5_station_indices') = 'array'
                   then x.line->'ps5_station_indices'
                 else '[]'::jsonb
               end
             ) with ordinality as t(e, ord)
        where e ~ '^[0-9]+$'
      ),
      '{}'::int[]
    ),

    coalesce(nullif(x.line->>'ps5_units', '')::int, 1),
    x.status,

    -- Never a name: see the header.
    null::text
  from lines x
  -- A booking whose start passed up to 15 minutes ago is still shown as
  -- "due now" (the customer may be running late). Converted bookings are
  -- already gone: only status 'confirmed' is read above.
  where x.starts_at >= now() - interval '15 minutes'
    and x.starts_at <  now() + interval '7 days'
    and x.service_type in ('ps5', 'vr', 'simulator', 'theatre')
  order by x.starts_at
  limit 300;
$$;

comment on function public.tv_upcoming_bookings() is
  'Public in-shop TV board feed: confirmed bookings for the next 7 days. '
  'Anon-callable by design. No customer names, ids, phones, staff or '
  'financial data — see the migration header before adding a column.';

revoke all on function public.tv_upcoming_bookings() from public;
grant execute on function public.tv_upcoming_bookings() to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Realtime: ping the board when a booking changes
-- ---------------------------------------------------------------------------
-- Reuses the contentless `tv-board` ping from
-- 20260825000000_tv_board_broadcast.sql (web repo); the board answers it by
-- re-calling the allow-listed RPCs. The ping carries no booking data.
--
-- Only attached when that function exists, so this migration also applies
-- cleanly to a database (or a fresh `db reset`) that never had the ping. The
-- board still works without it; bookings then refresh on the next ping.
do $$
begin
  if to_regprocedure('public.tv_board_notify()') is not null then
    drop trigger if exists tv_board_notify on public.bookings;
    create trigger tv_board_notify
      after insert or update or delete on public.bookings
      for each statement execute function public.tv_board_notify();
  end if;
end $$;
