import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/tv_repository.dart';
import '../models/resource_layout.dart';
import '../models/service_type.dart';
import '../models/tv_active_session.dart';
import '../models/tv_upcoming_booking.dart';

class TvBoardController extends ChangeNotifier {
  TvBoardController(this._repository);

  final TvRepository _repository;

  /// Coalesces the burst of pings a single staff action can produce (a
  /// session row plus its service lines all change at once) into one
  /// refetch.
  static const _debounce = Duration(milliseconds: 300);

  List<TvActiveSession> sessions = const [];
  ResourceLayout layout = ResourceLayout.empty;
  bool loading = true;
  Object? error;

  /// Confirmed bookings for the coming days from both sources — staff bookings
  /// (`tv_upcoming_bookings()`) and confirmed website bookings (the
  /// `tv-website-bookings` Edge Function) — merged, soonest first. Read-only.
  List<TvUpcomingBooking> get upcomingBookings => _mergedBookings;

  /// False until at least one bookings feed has answered. The schedule
  /// section stays hidden until then, so a backend without either feed
  /// renders exactly the board it always did.
  bool get bookingsAvailable => _normalAvailable || _websiteAvailable;

  // The two sources are kept apart so each can fail, lag or refresh on its
  // own schedule without disturbing the other's last good list.
  List<TvUpcomingBooking> _normalBookings = const [];
  List<TvUpcomingBooking> _websiteBookings = const [];
  List<TvUpcomingBooking> _mergedBookings = const [];
  bool _normalAvailable = false;
  bool _websiteAvailable = false;

  /// No polling. The board shows confirmed bookings only, and confirming a
  /// website booking in the staff app writes `public.bookings`, which fires
  /// the `tv-board` ping — so the website feed is re-read on that ping, on
  /// pull-to-refresh and at start-up, never on a timer.
  ///
  /// The Edge Function caches its answer (website data 30 s, response 20 s),
  /// so the read right after a ping can still be stale. One follow-up read,
  /// [websiteFollowUpDelay] after the LAST ping of a burst, picks up the fresh
  /// answer. It only ever happens in response to a real change.
  static const websiteFollowUpDelay = Duration(seconds: 35);
  Timer? _websiteFollowUp;
  bool _websiteInFlight = false;

  StreamSubscription<void>? _changes;
  Timer? _debounceTimer;
  bool _refreshing = false;
  bool _disposed = false;

  /// Sessions that occupy a numbered PS5 station, keyed by station index.
  /// Built once per refresh so the grid does not rescan the list per tile.
  Map<int, TvActiveSession> _ps5ByStation = const {};
  Map<int, TvActiveSession> get ps5ByStation => _ps5ByStation;

  /// PS5 sessions we could not place on a station — either the RPC gave no
  /// indices, or an index falls outside the configured layout. Shown as
  /// their own tiles so a live session is never silently dropped.
  List<TvActiveSession> unplacedPs5 = const [];

  /// Everything that isn't a numbered PS5 station: VR, simulator, theatre.
  List<TvActiveSession> otherServices = const [];

  Future<void> init() async {
    // Not awaited: the website feed is optional and runs outside
    // [_refreshing], so it can never delay or block the live board.
    unawaited(_refreshWebsite());
    await _refresh();
    // Push, not poll: a database trigger broadcasts on the `tv-board` topic
    // whenever a session changes, and we answer each ping by re-reading the
    // RPC. The ping carries no data, so nothing sensitive rides the public
    // channel. Countdowns tick locally in between, so the numbers stay
    // smooth without any network traffic at all.
    _changes = _repository.watchBoardChanges().listen((_) {
      _debounceTimer?.cancel();
      _debounceTimer = Timer(_debounce, () {
        unawaited(_refreshWebsite());
        _scheduleWebsiteFollowUp();
        _refresh();
      });
    });
  }

  /// Manual re-read, e.g. from pull-to-refresh. Shares [_refresh]'s guard,
  /// so a pull during a realtime-triggered fetch does not double up. The
  /// website feed is kicked off too, but not awaited.
  Future<void> refresh() {
    unawaited(_refreshWebsite());
    return _refresh();
  }

  /// One-shot (not periodic): a later ping replaces it rather than adding
  /// another, so a burst of changes still costs a single follow-up.
  void _scheduleWebsiteFollowUp() {
    _websiteFollowUp?.cancel();
    _websiteFollowUp = Timer(websiteFollowUpDelay, _refreshWebsite);
  }

  /// Re-reads website bookings. Never throws, never touches [_refreshing],
  /// and skips if a request is already out, so a slow website API can
  /// neither stack requests nor hold up sessions or staff bookings. A failure
  /// keeps the last good list.
  Future<void> _refreshWebsite() async {
    if (_websiteInFlight || _disposed) return;
    _websiteInFlight = true;
    try {
      final bookings = await _repository.fetchWebsiteBookings();
      if (_disposed) return;
      _websiteBookings = bookings;
      _websiteAvailable = true;
      _mergeBookings();
      notifyListeners();
    } catch (_) {
      // Keep the last good list; the next ping, pull or poll retries.
    } finally {
      _websiteInFlight = false;
    }
  }

  /// Merges both sources. Only CONFIRMED bookings are ever shown on the
  /// board; both feeds already filter server-side, and this is the second
  /// lock in case an older backend still returns pending rows.
  void _mergeBookings() {
    _mergedBookings = [
      ..._normalBookings,
      ..._websiteBookings,
    ].where((b) => b.confirmed).toList()
      ..sort((a, b) {
        final byTime = a.startsAt.compareTo(b.startsAt);
        if (byTime != 0) return byTime;
        // Same minute: staff bookings first, so the order is deterministic.
        if (a.fromWebsite == b.fromWebsite) return 0;
        return a.fromWebsite ? 1 : -1;
      });
  }

  Future<void> _refresh() async {
    if (_refreshing || _disposed) return;
    _refreshing = true;
    try {
      // All three requests start together, so a cold load costs one round
      // trip instead of three back to back.
      //
      // Layout is near-static, so fetch it once and then only retry while
      // we still have nothing — a cold start that failed shouldn't leave
      // the board with no stations forever. A failure resolves to null:
      // station labels are a display nicety; active sessions still render
      // without them.
      final layoutFuture = layout.isEmpty
          ? Future.sync(_repository.fetchResourceLayout)
              .then<ResourceLayout?>((l) => l, onError: (_) => null)
          : null;
      // Bookings are a separate, optional feed. A failure there resolves to
      // null (keep the last good schedule) and never takes the live session
      // board down with it.
      final bookingsFuture = Future.sync(_repository.fetchUpcomingBookings)
          .then<List<TvUpcomingBooking>?>((b) => b, onError: (_) => null);
      final sessionsFuture = Future.sync(_repository.fetchActiveSessions);

      // Await sessions first: it is the only future that can throw, and it
      // must have a listener before it fails or Dart reports the error as
      // unhandled. The other two never throw.
      final fetched = await sessionsFuture;
      if (layoutFuture != null) {
        layout = await layoutFuture ?? layout;
      }
      sessions = fetched;
      _partition();
      error = null;

      // Paint the live board now rather than waiting on the schedule feed;
      // it fills in below once it answers.
      loading = false;
      if (!_disposed) notifyListeners();

      final bookings = await bookingsFuture;
      if (bookings != null) {
        _normalBookings = bookings;
        _normalAvailable = true;
        _mergeBookings();
      }
    } catch (e) {
      error = e;
    } finally {
      loading = false;
      _refreshing = false;
      if (!_disposed) notifyListeners();
    }
  }

  void _partition() {
    final byStation = <int, TvActiveSession>{};
    final unplaced = <TvActiveSession>[];
    final others = <TvActiveSession>[];
    final stationCount = layout.ps5Stations.length;

    for (final session in sessions) {
      if (session.serviceType != ServiceType.ps5) {
        others.add(session);
        continue;
      }
      final valid = session.ps5StationIndices
          .where((i) => i >= 0 && i < stationCount)
          .toList();
      if (valid.isEmpty) {
        unplaced.add(session);
        continue;
      }
      for (final index in valid) {
        byStation[index] = session;
      }
    }

    _ps5ByStation = byStation;
    unplacedPs5 = unplaced;
    otherServices = others;
  }

  @override
  void dispose() {
    _disposed = true;
    _debounceTimer?.cancel();
    _websiteFollowUp?.cancel();
    _changes?.cancel();
    super.dispose();
  }
}
