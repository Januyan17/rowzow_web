import 'service_type.dart';

/// One upcoming booked slot, as returned by the `tv_upcoming_bookings()` RPC.
///
/// SAFETY: this mirrors that function's allow-listed column set exactly.
/// Both feeds always send [customerName] as null — no customer name is
/// published on the schedule, and the card shows "Reserved". No ids, phone numbers, staff
/// names, prices or advance payments — never add them here, and never read
/// the `bookings` table directly (anon has no grant on it by design).
class TvUpcomingBooking {
  const TvUpcomingBooking({
    required this.serviceType,
    required this.startsAt,
    this.plannedDurationMinutes,
    this.ps5StationIndices = const [],
    this.ps5Units = 1,
    this.confirmed = false,
    this.customerName,
    this.fromWebsite = false,
  });

  final ServiceType serviceType;

  /// Local time.
  final DateTime startsAt;

  /// null when the booking has no planned length (VR / simulator are booked
  /// by games, and a PS5 booking may be open-ended).
  final int? plannedDurationMinutes;

  /// 0-based indices into the layout's PS5 stations. Empty when not assigned.
  final List<int> ps5StationIndices;
  final int ps5Units;

  /// Confirmed by staff; otherwise still pending.
  final bool confirmed;

  /// Always null from both feeds today (names are not published); kept so
  /// the card can still render one if a feed ever supplies it.
  final String? customerName;

  /// A confirmed booking made on rowzow.com, from the `tv-website-bookings`
  /// Edge Function rather than the `tv_upcoming_bookings()` RPC.
  final bool fromWebsite;

  DateTime? get endsAt {
    final minutes = plannedDurationMinutes;
    if (minutes == null || minutes <= 0) return null;
    return startsAt.add(Duration(minutes: minutes));
  }

  /// How long after its start a booking stays on the schedule (as "due now").
  /// After that it drops off, whatever its planned length: by then the
  /// customer has either checked in (and shows as a live session) or not.
  static const dueGrace = Duration(minutes: 15);

  /// True from the booked start until [dueGrace] past it — the customer is
  /// due right now.
  bool isDueAt(DateTime now) {
    if (now.isBefore(startsAt)) return false;
    return now.isBefore(startsAt.add(dueGrace));
  }

  /// Whether the booking still belongs on the schedule at [now].
  bool isVisibleAt(DateTime now) => now.isBefore(startsAt.add(dueGrace));

  factory TvUpcomingBooking.fromJson(
    Map<String, dynamic> json, {
    bool fromWebsite = false,
  }) {
    final name = json['customer_name']?.toString().trim();
    return TvUpcomingBooking(
      serviceType: ServiceType.fromString(json['service_type'] as String?),
      startsAt: _parseUtc(json['starts_at'] as String),
      plannedDurationMinutes: (json['planned_duration_minutes'] as num?)
          ?.toInt(),
      ps5StationIndices:
          (json['ps5_station_indices'] as List?)
              ?.whereType<num>()
              .map((e) => e.toInt())
              .toList() ??
          const [],
      ps5Units: (json['ps5_units'] as num?)?.toInt() ?? 1,
      confirmed: json['status']?.toString().toLowerCase() == 'confirmed',
      customerName: (name == null || name.isEmpty) ? null : name,
      fromWebsite: fromWebsite,
    );
  }

  static DateTime _parseUtc(String raw) {
    final parsed = DateTime.parse(raw);
    if (parsed.isUtc) return parsed.toLocal();
    // No offset: the RPC documents UTC, so pin the wall-clock reading to UTC.
    return DateTime.utc(
      parsed.year,
      parsed.month,
      parsed.day,
      parsed.hour,
      parsed.minute,
      parsed.second,
      parsed.millisecond,
      parsed.microsecond,
    ).toLocal();
  }
}
