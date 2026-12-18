import 'package:flutter/material.dart';

import '../models/resource_layout.dart';
import '../models/service_type.dart';
import '../models/tv_upcoming_booking.dart';
import '../theme/app_colors.dart';
import 'glass_panel.dart';
import 'live_pulse_dot.dart';

/// Read-only schedule of upcoming bookings, so customers can see which slots
/// are already reserved before they walk up or book.
///
/// Purely a view: nothing here can create, change or cancel a booking.
///
/// Two shapes:
///  * [sidebar] — a fixed-width column beside the stations on large screens;
///    the list scrolls inside the panel so it is always on screen on a TV.
///  * inline (default) — a full-width section under the stations, with the
///    cards laid out in a responsive grid.
class UpcomingBookingsSchedule extends StatefulWidget {
  const UpcomingBookingsSchedule({
    super.key,
    required this.bookings,
    required this.layout,
    required this.now,
    this.sidebar = false,
  });

  final List<TvUpcomingBooking> bookings;
  final ResourceLayout layout;
  final DateTime now;
  final bool sidebar;

  /// How long after its start a booking with no planned end is still shown
  /// (as "due now") before it drops off the schedule.
  static const dueGrace = Duration(minutes: 30);

  @override
  State<UpcomingBookingsSchedule> createState() =>
      _UpcomingBookingsScheduleState();
}

class _UpcomingBookingsScheduleState extends State<UpcomingBookingsSchedule> {
  /// The day the viewer picked, or null to follow the default (today, or the
  /// first day that has bookings).
  DateTime? _pickedDay;

  static DateTime _dayOf(DateTime t) => DateTime(t.year, t.month, t.day);

  /// Bookings still relevant at [now]: not yet started, or due right now.
  List<TvUpcomingBooking> _visible(DateTime now) {
    final list = widget.bookings.where((b) {
      final end =
          b.endsAt ?? b.startsAt.add(UpcomingBookingsSchedule.dueGrace);
      return end.isAfter(now);
    }).toList()..sort((a, b) => a.startsAt.compareTo(b.startsAt));
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final now = widget.now;
    final today = _dayOf(now);
    final visible = _visible(now);

    // Group by calendar day; always offer "Today", even when it is empty.
    final byDay = <DateTime, List<TvUpcomingBooking>>{today: []};
    for (final b in visible) {
      final day = _dayOf(b.startsAt);
      if (day.isBefore(today)) {
        // Started yesterday and still running past midnight: file under today.
        byDay[today]!.add(b);
      } else {
        byDay.putIfAbsent(day, () => []).add(b);
      }
    }
    final days = byDay.keys.toList()..sort();

    var selected = _pickedDay;
    if (selected == null || !byDay.containsKey(selected)) {
      selected = byDay[today]!.isNotEmpty
          ? today
          : days.firstWhere((d) => byDay[d]!.isNotEmpty, orElse: () => today);
    }
    final dayBookings = byDay[selected]!;

    final header = _Header(total: visible.length, sidebar: widget.sidebar);
    final tabs = _DayTabs(
      days: days,
      counts: {for (final d in days) d: byDay[d]!.length},
      selected: selected,
      today: today,
      onSelect: (d) => setState(() => _pickedDay = d),
    );

    if (widget.sidebar) {
      return GlassPanel(
        accent: AppColors.auroraViolet,
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            header,
            const SizedBox(height: 12),
            tabs,
            const SizedBox(height: 12),
            Expanded(
              child: dayBookings.isEmpty
                  ? _EmptyDay(isToday: selected == today)
                  : ListView.separated(
                      padding: EdgeInsets.zero,
                      itemCount: dayBookings.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (context, i) => _BookingCard(
                        booking: dayBookings[i],
                        layout: widget.layout,
                        now: now,
                        compact: true,
                      ),
                    ),
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        const SizedBox(height: 10),
        GlassPanel(
          accent: AppColors.auroraViolet,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              tabs,
              const SizedBox(height: 14),
              if (dayBookings.isEmpty)
                SizedBox(
                  height: 140,
                  child: _EmptyDay(isToday: selected == today),
                )
              else
                LayoutBuilder(
                  builder: (context, constraints) {
                    final isMobile = constraints.maxWidth < 600;
                    final columns = (constraints.maxWidth / 360).floor().clamp(
                      1,
                      4,
                    );
                    final spacing = isMobile ? 10.0 : 14.0;
                    final width =
                        (constraints.maxWidth - spacing * (columns - 1)) /
                        columns;
                    return Wrap(
                      spacing: spacing,
                      runSpacing: spacing,
                      children: [
                        for (final b in dayBookings)
                          SizedBox(
                            width: width,
                            child: _BookingCard(
                              booking: b,
                              layout: widget.layout,
                              now: now,
                              compact: isMobile,
                            ),
                          ),
                      ],
                    );
                  },
                ),
            ],
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Header
// ---------------------------------------------------------------------------

class _Header extends StatelessWidget {
  const _Header({required this.total, required this.sidebar});

  final int total;
  final bool sidebar;

  @override
  Widget build(BuildContext context) {
    const color = AppColors.auroraViolet;
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.all(5),
          decoration: ShapeDecoration(
            color: color.withValues(alpha: 0.15),
            shape: panelShape(
              9,
              side: BorderSide(color: color.withValues(alpha: 0.6)),
            ),
          ),
          child: const Icon(Icons.event_note_rounded, size: 14, color: color),
        ),
        const SizedBox(width: 10),
        Flexible(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              'UPCOMING BOOKINGS',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: Colors.white.withValues(alpha: 0.85),
                letterSpacing: 1.6,
              ),
            ),
          ),
        ),
        const SizedBox(width: 10),
        PillTag(
          label: '$total',
          color: color,
          icon: Icons.schedule_rounded,
          compact: true,
        ),
        if (!sidebar) ...[
          const SizedBox(width: 12),
          Expanded(
            child: Container(
              height: 1,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    color.withValues(alpha: 0.6),
                    color.withValues(alpha: 0),
                  ],
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Day tabs
// ---------------------------------------------------------------------------

class _DayTabs extends StatelessWidget {
  const _DayTabs({
    required this.days,
    required this.counts,
    required this.selected,
    required this.today,
    required this.onSelect,
  });

  final List<DateTime> days;
  final Map<DateTime, int> counts;
  final DateTime selected;
  final DateTime today;
  final ValueChanged<DateTime> onSelect;

  static const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  static const _months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  String _label(DateTime d) {
    final diff = d.difference(today).inDays;
    if (diff == 0) return 'Today';
    if (diff == 1) return 'Tomorrow';
    return '${_weekdays[d.weekday - 1]} ${d.day} ${_months[d.month - 1]}';
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final d in days) ...[
            _DayChip(
              label: _label(d),
              count: counts[d] ?? 0,
              active: d == selected,
              onTap: () => onSelect(d),
            ),
            if (d != days.last) const SizedBox(width: 8),
          ],
        ],
      ),
    );
  }
}

class _DayChip extends StatelessWidget {
  const _DayChip({
    required this.label,
    required this.count,
    required this.active,
    required this.onTap,
  });

  final String label;
  final int count;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    const color = AppColors.auroraViolet;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        customBorder: panelShape(20),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: ShapeDecoration(
            color: active
                ? color.withValues(alpha: 0.22)
                : Colors.white.withValues(alpha: 0.04),
            shape: panelShape(
              20,
              side: BorderSide(
                color: active
                    ? color.withValues(alpha: 0.75)
                    : Colors.white.withValues(alpha: 0.10),
              ),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.4,
                  color: active ? Colors.white : Colors.white60,
                ),
              ),
              if (count > 0) ...[
                const SizedBox(width: 7),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1,
                  ),
                  decoration: ShapeDecoration(
                    color: active
                        ? color.withValues(alpha: 0.55)
                        : Colors.white.withValues(alpha: 0.10),
                    shape: panelShape(10),
                  ),
                  child: Text(
                    '$count',
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Booking card
// ---------------------------------------------------------------------------

class _BookingCard extends StatelessWidget {
  const _BookingCard({
    required this.booking,
    required this.layout,
    required this.now,
    this.compact = false,
  });

  final TvUpcomingBooking booking;
  final ResourceLayout layout;
  final DateTime now;
  final bool compact;

  String get _title {
    final b = booking;
    switch (b.serviceType) {
      case ServiceType.ps5:
        final labels = [
          for (final i in b.ps5StationIndices)
            if (i >= 0 && i < layout.ps5Stations.length)
              layout.ps5Stations[i].label.trim().isNotEmpty
                  ? layout.ps5Stations[i].label.trim()
                  : 'Station ${i + 1}'
            else
              'Station ${i + 1}',
        ];
        if (labels.isNotEmpty) return 'PS5 · ${labels.join(', ')}';
        return b.ps5Units > 1 ? 'PS5 × ${b.ps5Units}' : 'PS5';
      case ServiceType.vr:
        return 'VR';
      case ServiceType.simulator:
        return 'Simulator';
      case ServiceType.theatre:
        return 'Mini Theatre';
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = booking;
    final accent = AppColors.forServiceType(b.serviceType);
    final due = b.isDueAt(now);
    final end = b.endsAt;

    final timeColumn = SizedBox(
      width: compact ? 74 : 84,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              formatClock(b.startsAt),
              style: TextStyle(
                fontSize: compact ? 17 : 19,
                fontWeight: FontWeight.w800,
                color: Colors.white,
                fontFeatures: const [FontFeature.tabularFigures()],
                shadows: softGlow(accent, strength: 0.5),
              ),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            end != null ? 'to ${formatClock(end)}' : 'start time',
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: Colors.white.withValues(alpha: 0.45),
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );

    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(
              AppColors.iconForServiceType(b.serviceType),
              size: 15,
              color: accent,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                _title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: compact ? 14 : 15,
                  fontWeight: FontWeight.w700,
                  color: accent,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          [
            b.customerName ?? 'Reserved',
            if (b.plannedDurationMinutes != null)
              formatDuration(b.plannedDurationMinutes!),
          ].join('  ·  '),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w500,
            color: Colors.white.withValues(alpha: 0.70),
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            if (due)
              const _NowPill()
            else
              _MiniPill(
                label: formatRelative(b.startsAt, now),
                color: AppColors.auroraCyan,
                icon: Icons.timer_outlined,
              ),
            _MiniPill(
              label: b.confirmed ? 'CONFIRMED' : 'PENDING',
              color: b.confirmed ? AppColors.available : AppColors.warning,
              icon: b.confirmed
                  ? Icons.check_circle_outline_rounded
                  : Icons.hourglass_top_rounded,
            ),
            // Booked online at rowzow.com and not yet confirmed by staff.
            // Only website bookings get it, so staff-made cards are unchanged.
            if (b.fromWebsite)
              const PillTag(
                label: 'WEBSITE',
                color: AppColors.auroraViolet,
                icon: Icons.language_rounded,
                compact: true,
              ),
          ],
        ),
      ],
    );

    final shape = panelShape(
      16,
      side: BorderSide(
        color: due
            ? AppColors.live.withValues(alpha: 0.55)
            : Colors.white.withValues(alpha: 0.08),
      ),
    );

    return Container(
      decoration: ShapeDecoration(
        shape: shape,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color.alphaBlend(
              accent.withValues(alpha: due ? 0.14 : 0.08),
              AppColors.cardBackground.withValues(alpha: 0.85),
            ),
            AppColors.cardBackground.withValues(alpha: 0.70),
          ],
        ),
      ),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Activity-coloured rail, matching the station tiles.
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 12, 0, 12),
              child: Container(
                width: 3,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(4),
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [accent, accent.withValues(alpha: 0.15)],
                  ),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  12,
                  compact ? 11 : 13,
                  12,
                  compact ? 11 : 13,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    timeColumn,
                    Container(
                      width: 1,
                      margin: const EdgeInsets.symmetric(horizontal: 10),
                      color: Colors.white.withValues(alpha: 0.08),
                    ),
                    Expanded(child: details),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniPill extends StatelessWidget {
  const _MiniPill({required this.label, required this.color, this.icon});

  final String label;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: ShapeDecoration(
        color: color.withValues(alpha: 0.12),
        shape: panelShape(
          12,
          side: BorderSide(color: color.withValues(alpha: 0.35)),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 11, color: color),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.6,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _NowPill extends StatelessWidget {
  const _NowPill();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: ShapeDecoration(
        color: AppColors.live.withValues(alpha: 0.14),
        shape: panelShape(
          12,
          side: BorderSide(color: AppColors.live.withValues(alpha: 0.5)),
        ),
      ),
      child: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          LivePulseDot(),
          SizedBox(width: 6),
          Text(
            'DUE NOW',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.8,
              color: AppColors.live,
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyDay extends StatelessWidget {
  const _EmptyDay({required this.isToday});

  final bool isToday;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.event_available_rounded,
            size: 34,
            color: AppColors.available.withValues(alpha: 0.8),
          ),
          const SizedBox(height: 10),
          Text(
            isToday ? 'No more bookings today' : 'No bookings this day',
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'Walk-ins welcome — every slot is open',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12.5,
              color: Colors.white.withValues(alpha: 0.5),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Formatting
// ---------------------------------------------------------------------------

/// "6:30 PM".
String formatClock(DateTime t) {
  final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final period = t.hour < 12 ? 'AM' : 'PM';
  return '$h:${t.minute.toString().padLeft(2, '0')} $period';
}

/// "45 min", "2 hrs", "1h 30m".
String formatDuration(int minutes) {
  final h = minutes ~/ 60;
  final m = minutes % 60;
  if (h == 0) return '$m min';
  if (m == 0) return h == 1 ? '1 hr' : '$h hrs';
  return '${h}h ${m}m';
}

/// "in 12 min", "in 2h 15m", "in 3 days".
String formatRelative(DateTime at, DateTime now) {
  final diff = at.difference(now);
  if (diff.inSeconds <= 0) return 'STARTING';
  final mins = (diff.inSeconds / 60).ceil();
  if (mins < 60) return 'IN $mins MIN';
  if (diff.inHours < 24) {
    final h = mins ~/ 60;
    final m = mins % 60;
    return m == 0 ? 'IN ${h}H' : 'IN ${h}H ${m}M';
  }
  final days = DateTime(at.year, at.month, at.day)
      .difference(DateTime(now.year, now.month, now.day))
      .inDays;
  return days == 1 ? 'TOMORROW' : 'IN $days DAYS';
}
