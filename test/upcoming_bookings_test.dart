import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rowzow_web/data/tv_repository.dart';
import 'package:rowzow_web/models/ps5_station.dart';
import 'package:rowzow_web/models/resource_layout.dart';
import 'package:rowzow_web/models/service_type.dart';
import 'package:rowzow_web/models/tv_active_session.dart';
import 'package:rowzow_web/models/tv_upcoming_booking.dart';
import 'package:rowzow_web/pages/tv_board_page.dart';
import 'package:rowzow_web/state/tv_board_controller.dart';
import 'package:rowzow_web/widgets/upcoming_bookings_schedule.dart';

class _Repo implements TvRepository {
  _Repo({
    this.bookings = const [],
    this.bookingsFail = false,
    this.website = const [],
    this.websiteFail = true,
    this.sessions = const [],
    this.websiteGate,
    this.changes,
  });

  /// The `tv-board` ping stream; none when null.
  final Stream<void>? changes;

  final List<TvActiveSession> sessions;

  /// When set, website fetches wait on it, to simulate a slow website API.
  final Completer<void>? websiteGate;
  int websiteCalls = 0;

  final List<TvUpcomingBooking> bookings;
  final bool bookingsFail;
  final List<TvUpcomingBooking> website;

  /// Defaults to failing, so the tests written before the website feed
  /// existed see exactly the single-source behaviour they were written for.
  final bool websiteFail;

  @override
  Future<List<TvActiveSession>> fetchActiveSessions() async => sessions;

  @override
  Future<List<TvUpcomingBooking>> fetchUpcomingBookings() async {
    if (bookingsFail) throw Exception('function tv_upcoming_bookings missing');
    return bookings;
  }

  @override
  Future<List<TvUpcomingBooking>> fetchWebsiteBookings() async {
    websiteCalls++;
    if (websiteGate != null) await websiteGate!.future;
    if (websiteFail) throw Exception('tv-website-bookings 502');
    return website;
  }

  @override
  Future<ResourceLayout> fetchResourceLayout() async => _layout;

  @override
  Stream<void> watchBoardChanges() => changes ?? const Stream<void>.empty();
}

const _layout = ResourceLayout(
  ps5Stations: [
    Ps5Station(label: 'Alpha'),
    Ps5Station(label: 'Beta'),
  ],
  vrUnits: 1,
);

Future<void> _pump(WidgetTester tester, TvBoardController c) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(brightness: Brightness.dark),
      home: TvBoardPage(controller: c),
    ),
  );
  await tester.pump();
}

void main() {
  group('TvUpcomingBooking.fromJson', () {
    test('parses the RPC row and converts UTC to local', () {
      final b = TvUpcomingBooking.fromJson({
        'service_type': 'ps5',
        'starts_at': '2026-12-20T10:00:00+00:00',
        'planned_duration_minutes': 90,
        'ps5_station_indices': [1],
        'ps5_units': 1,
        'status': 'confirmed',
        'customer_name': 'Januyan S.',
      });
      expect(b.serviceType, ServiceType.ps5);
      expect(b.startsAt, DateTime.utc(2026, 12, 20, 10).toLocal());
      expect(b.endsAt, b.startsAt.add(const Duration(minutes: 90)));
      expect(b.ps5StationIndices, [1]);
      expect(b.confirmed, isTrue);
      expect(b.customerName, 'Januyan S.');
    });

    test('tolerates missing optional fields', () {
      final b = TvUpcomingBooking.fromJson({
        'service_type': 'vr',
        'starts_at': '2026-12-20T10:00:00Z',
        'status': 'pending',
        'customer_name': '  ',
      });
      expect(b.plannedDurationMinutes, isNull);
      expect(b.endsAt, isNull);
      expect(b.confirmed, isFalse);
      expect(b.customerName, isNull);
    });

    test('drops off 15 minutes after its start, even with a long plan', () {
      final start = DateTime(2026, 12, 20, 18);
      final b = TvUpcomingBooking.fromJson({
        'service_type': 'ps5',
        'starts_at': start.toUtc().toIso8601String(),
        'planned_duration_minutes': 120,
        'status': 'confirmed',
      });
      final before = start.subtract(const Duration(minutes: 1));
      final at14 = start.add(const Duration(minutes: 14));
      final at15 = start.add(const Duration(minutes: 15));
      expect(b.isVisibleAt(before), isTrue);
      expect(b.isDueAt(before), isFalse);
      expect(b.isVisibleAt(at14), isTrue);
      expect(b.isDueAt(at14), isTrue);
      expect(b.isVisibleAt(at15), isFalse);
      expect(b.isDueAt(at15), isFalse);
    });
  });

  test('formatters', () {
    expect(formatClock(DateTime(2026, 1, 1, 0, 5)), '12:05 AM');
    expect(formatClock(DateTime(2026, 1, 1, 18, 30)), '6:30 PM');
    expect(formatDuration(45), '45 min');
    expect(formatDuration(120), '2 hrs');
    expect(formatDuration(90), '1h 30m');
    final now = DateTime(2026, 1, 1, 12);
    expect(
      formatRelative(now.add(const Duration(minutes: 12)), now),
      'IN 12 MIN',
    );
    expect(
      formatRelative(now.add(const Duration(hours: 2, minutes: 15)), now),
      'IN 2H 15M',
    );
    expect(formatRelative(DateTime(2026, 1, 4, 9), now), 'IN 3 DAYS');
  });

  test('a failing bookings feed never breaks the live board', () async {
    final c = TvBoardController(_Repo(bookingsFail: true));
    await c.init();
    expect(c.error, isNull);
    expect(c.bookingsAvailable, isFalse);
    expect(c.upcomingBookings, isEmpty);
    c.dispose();
  });

  testWidgets('schedule is hidden when the bookings feed is unavailable', (
    tester,
  ) async {
    await _pump(tester, TvBoardController(_Repo(bookingsFail: true)));
    expect(find.text('UPCOMING BOOKINGS'), findsNothing);
    expect(find.text('Alpha'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('shows an upcoming booking with its station, time and status', (
    tester,
  ) async {
    final start = DateTime.now().add(const Duration(hours: 2));
    final booking = TvUpcomingBooking(
      serviceType: ServiceType.ps5,
      startsAt: start,
      plannedDurationMinutes: 60,
      ps5StationIndices: const [1],
      confirmed: true,
      customerName: 'Januyan S.',
    );
    await _pump(tester, TvBoardController(_Repo(bookings: [booking])));

    expect(find.text('UPCOMING BOOKINGS'), findsOneWidget);
    expect(find.text('PS5 · Beta'), findsOneWidget);
    expect(find.text(formatClock(start)), findsOneWidget);
    expect(
      find.text('to ${formatClock(start.add(const Duration(hours: 1)))}'),
      findsOneWidget,
    );
    expect(find.text('CONFIRMED'), findsOneWidget);
    expect(find.textContaining('Januyan S.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('an empty schedule says so instead of hiding', (tester) async {
    await _pump(tester, TvBoardController(_Repo()));
    expect(find.text('UPCOMING BOOKINGS'), findsOneWidget);
    expect(find.text('Today'), findsOneWidget);
    expect(find.text('No more bookings today'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('wide screens show the schedule as a sidebar', (tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final booking = TvUpcomingBooking(
      serviceType: ServiceType.vr,
      startsAt: DateTime.now().add(const Duration(minutes: 40)),
      confirmed: true,
    );
    await _pump(tester, TvBoardController(_Repo(bookings: [booking])));

    expect(find.text('UPCOMING BOOKINGS'), findsOneWidget);
    expect(find.text('CONFIRMED'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('phone layout renders bookings without overflow', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final now = DateTime.now();
    final bookings = [
      TvUpcomingBooking(
        serviceType: ServiceType.theatre,
        startsAt: now.add(const Duration(hours: 1)),
        plannedDurationMinutes: 120,
        customerName: 'A Very Long Customer Name Indeed',
        confirmed: true,
      ),
      TvUpcomingBooking(
        serviceType: ServiceType.ps5,
        startsAt: now.add(const Duration(days: 2)),
        ps5StationIndices: const [0, 1],
        confirmed: true,
      ),
    ];
    await _pump(tester, TvBoardController(_Repo(bookings: bookings)));
    expect(find.text('Mini Theatre'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Another day's bookings sit behind their own day tab.
    expect(find.text('PS5 · Alpha, Beta'), findsNothing);
    final dayTab = find.textContaining(
      ' ${now.add(const Duration(days: 2)).day} ',
    );
    await tester.ensureVisible(dayTab);
    await tester.pump();
    await tester.tap(dayTab);
    await tester.pump();
    expect(find.text('PS5 · Alpha, Beta'), findsOneWidget);
    expect(find.text('Reserved'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  group('website bookings', () {
    final now = DateTime.now();
    TvUpcomingBooking staff(Duration inTime) => TvUpcomingBooking(
      serviceType: ServiceType.ps5,
      startsAt: now.add(inTime),
      ps5StationIndices: const [0],
      confirmed: true,
      customerName: 'Staff B.',
    );
    TvUpcomingBooking web(Duration inTime) => TvUpcomingBooking(
      serviceType: ServiceType.vr,
      startsAt: now.add(inTime),
      plannedDurationMinutes: 60,
      customerName: 'Web C.',
      confirmed: true,
      fromWebsite: true,
    );

    test('fromJson flags website rows only when asked', () {
      final json = {
        'service_type': 'vr',
        'starts_at': '2026-12-20T13:00:00.000Z',
        'status': 'pending',
      };
      expect(TvUpcomingBooking.fromJson(json).fromWebsite, isFalse);
      expect(
        TvUpcomingBooking.fromJson(json, fromWebsite: true).fromWebsite,
        isTrue,
      );
    });

    test('both sources are merged, soonest first', () async {
      final c = TvBoardController(
        _Repo(
          bookings: [
            staff(const Duration(hours: 3)),
            staff(const Duration(hours: 1)),
          ],
          website: [
            web(const Duration(hours: 2)),
            web(const Duration(minutes: 10)),
          ],
          websiteFail: false,
        ),
      );
      await c.init();
      await Future<void>.delayed(Duration.zero);
      expect(c.upcomingBookings.map((b) => b.fromWebsite), [
        true,
        false,
        true,
        false,
      ]);
      final times = c.upcomingBookings.map((b) => b.startsAt).toList();
      expect(times, [...times]..sort());
      c.dispose();
    });

    test(
      'a failing website feed leaves sessions and staff bookings intact',
      () async {
        final session = TvActiveSession(
          serviceType: ServiceType.vr,
          startTime: now,
        );
        final c = TvBoardController(
          _Repo(
            sessions: [session],
            bookings: [staff(const Duration(hours: 1))],
          ),
        );
        await c.init();
        await Future<void>.delayed(Duration.zero);
        expect(c.error, isNull);
        expect(c.sessions, hasLength(1));
        expect(c.upcomingBookings, hasLength(1));
        expect(c.upcomingBookings.single.fromWebsite, isFalse);
        expect(c.bookingsAvailable, isTrue);
        c.dispose();
      },
    );

    test('a slow website feed never delays the board', () async {
      final gate = Completer<void>();
      final repo = _Repo(
        sessions: [
          TvActiveSession(serviceType: ServiceType.vr, startTime: now),
        ],
        bookings: [staff(const Duration(hours: 1))],
        website: [web(const Duration(minutes: 30))],
        websiteFail: false,
        websiteGate: gate,
      );
      final c = TvBoardController(repo);
      await c.init(); // returns although the website call is still pending
      expect(c.loading, isFalse);
      expect(c.sessions, hasLength(1));
      expect(c.upcomingBookings, hasLength(1));

      // A pull while the website call is out does not start a second one,
      // and the session refresh is not held up by it.
      await c.refresh();
      expect(repo.websiteCalls, 1);

      gate.complete();
      await Future<void>.delayed(Duration.zero);
      expect(c.upcomingBookings, hasLength(2));
      c.dispose();
    });

    testWidgets('the website feed is never polled on a timer', (tester) async {
      final repo = _Repo(websiteFail: false);
      await _pump(tester, TvBoardController(repo));
      expect(repo.websiteCalls, 1); // start-up read only

      // Ten idle minutes: no ping, no pull, so not a single extra request.
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(minutes: 1));
      }
      expect(repo.websiteCalls, 1);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a ping re-reads the website feed, plus one follow-up', (
      tester,
    ) async {
      final pings = StreamController<void>.broadcast();
      final repo = _Repo(websiteFail: false, changes: pings.stream);
      await _pump(tester, TvBoardController(repo));
      expect(repo.websiteCalls, 1);

      // A burst of pings (one staff action) -> one immediate read...
      for (var i = 0; i < 3; i++) {
        pings.add(null);
      }
      await tester.pump(const Duration(milliseconds: 400));
      expect(repo.websiteCalls, 2);

      // ...and exactly one follow-up once the server caches have expired.
      await tester.pump(TvBoardController.websiteFollowUpDelay);
      expect(repo.websiteCalls, 3);

      // Then silence: nothing repeats.
      await tester.pump(const Duration(minutes: 5));
      expect(repo.websiteCalls, 3);

      // Disposing the page cancels a pending follow-up (a pending timer
      // fails the test).
      pings.add(null);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpWidget(const SizedBox());
      await pings.close();
    });

    testWidgets('website-only feed still shows the schedule', (tester) async {
      await _pump(
        tester,
        TvBoardController(
          _Repo(
            bookingsFail: true,
            website: [web(const Duration(hours: 1))],
            websiteFail: false,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('UPCOMING BOOKINGS'), findsOneWidget);
      expect(find.text('WEBSITE'), findsOneWidget);
      expect(find.text('CONFIRMED'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    for (final size in const [
      Size(390, 844), // phone: inline, single column
      Size(1100, 900), // laptop: inline grid
      Size(1920, 1080), // TV: sidebar
    ]) {
      testWidgets('WEBSITE tag only on website bookings, no overflow at '
          '${size.width.toInt()}x${size.height.toInt()}', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await _pump(
          tester,
          TvBoardController(
            _Repo(
              // Minutes apart, so both land on the same day tab at any hour
              // (an hour ahead would cross midnight late in the evening).
              bookings: [staff(const Duration(minutes: 6))],
              website: [
                TvUpcomingBooking(
                  serviceType: ServiceType.theatre,
                  startsAt: now.add(const Duration(minutes: 5)),
                  plannedDurationMinutes: 150,
                  customerName: 'Averyveryverylongfirstname Q.',
                  confirmed: true,
                  fromWebsite: true,
                ),
              ],
              websiteFail: false,
            ),
          ),
        );
        await tester.pump();

        expect(find.text('WEBSITE'), findsOneWidget);
        expect(find.text('CONFIRMED'), findsNWidgets(2));
        // The tag sits in the website card, not the staff one.
        final webCard = find.ancestor(
          of: find.text('WEBSITE'),
          matching: find.byType(IntrinsicHeight),
        );
        expect(
          find.descendant(
            of: webCard.first,
            matching: find.text('Mini Theatre'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: webCard.first,
            matching: find.text('PS5 · Alpha'),
          ),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      });
    }

    test('pending bookings are never shown, from either source', () async {
      final pendingStaff = TvUpcomingBooking(
        serviceType: ServiceType.ps5,
        startsAt: now.add(const Duration(hours: 1)),
      );
      final pendingWeb = TvUpcomingBooking(
        serviceType: ServiceType.vr,
        startsAt: now.add(const Duration(hours: 2)),
        fromWebsite: true,
      );
      final c = TvBoardController(
        _Repo(
          bookings: [pendingStaff, staff(const Duration(hours: 3))],
          website: [pendingWeb, web(const Duration(hours: 4))],
          websiteFail: false,
        ),
      );
      await c.init();
      await Future<void>.delayed(Duration.zero);
      expect(c.upcomingBookings, hasLength(2));
      expect(c.upcomingBookings.every((b) => b.confirmed), isTrue);
      c.dispose();
    });

    testWidgets('a pending booking does not render a card', (tester) async {
      await _pump(
        tester,
        TvBoardController(
          _Repo(
            bookings: [
              TvUpcomingBooking(
                serviceType: ServiceType.ps5,
                startsAt: now.add(const Duration(hours: 1)),
                ps5StationIndices: const [1],
              ),
            ],
          ),
        ),
      );
      expect(find.text('PS5 · Beta'), findsNothing);
      expect(find.text('PENDING'), findsNothing);
      expect(find.text('No more bookings today'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
