import 'dart:convert';

import 'package:sip_store/sip_store.dart';

import 'rate_decision.dart';

/// Per-key counter persisted in the underlying [Store].
class PikeRecord {
  PikeRecord({required this.windowStart, required this.count, this.alarmUntil});

  /// Wall-clock when the current sample window opened.
  DateTime windowStart;

  /// Number of hits inside the current window.
  int count;

  /// If non-null, the source is in alarm state until this instant.
  DateTime? alarmUntil;

  @override
  String toString() =>
      'PikeRecord(windowStart: $windowStart, count: $count, '
      'alarmUntil: $alarmUntil)';
}

/// JSON codec for [PikeRecord] suitable for [JournaledStore].
final class PikeRecordCodec implements StoreCodec<PikeRecord> {
  const PikeRecordCodec();

  @override
  String encode(PikeRecord value) => jsonEncode(<String, Object?>{
    'ws': value.windowStart.microsecondsSinceEpoch,
    'c': value.count,
    'au': value.alarmUntil?.microsecondsSinceEpoch,
  });

  @override
  PikeRecord decode(String text) {
    final m = jsonDecode(text) as Map<String, dynamic>;
    return PikeRecord(
      windowStart: DateTime.fromMicrosecondsSinceEpoch(m['ws'] as int),
      count: m['c'] as int,
      alarmUntil: m['au'] == null
          ? null
          : DateTime.fromMicrosecondsSinceEpoch(m['au'] as int),
    );
  }
}

/// Kamailio `pike`-style per-source rate limiter.
///
/// For each tracked key the limiter maintains a sliding sample
/// window of width [samplingWindow]. While inside one window every
/// hit increments a counter; the first hit that pushes the counter
/// past [maxHitsPerWindow] trips an *alarm* — the key is then
/// blocked outright until [holdTime] elapses, regardless of arrival
/// rate. Once the hold expires the window resets and traffic flows
/// again.
///
/// State is persisted in any [Store] that maps `String -> PikeRecord`
/// — in-memory for an ephemeral counter, [JournaledStore] (with the
/// [PikeRecordCodec]) for one that survives a restart.
///
/// The limiter is not thread-safe across isolates; each isolate
/// should hold its own instance pointing at its own store.
final class PikeLimiter {
  PikeLimiter({
    required this.store,
    required this.samplingWindow,
    required this.maxHitsPerWindow,
    required this.holdTime,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       assert(maxHitsPerWindow > 0, 'maxHitsPerWindow must be positive'),
       assert(samplingWindow > Duration.zero, 'samplingWindow must be > 0'),
       assert(holdTime >= Duration.zero, 'holdTime must be >= 0');

  /// Backing store. Keys are application-supplied (typically source
  /// IP strings); values are [PikeRecord] counter snapshots.
  final Store<String, PikeRecord> store;

  /// Width of each sliding sample window.
  final Duration samplingWindow;

  /// How many hits inside one window are tolerated before the alarm
  /// trips on the *next* hit.
  final int maxHitsPerWindow;

  /// How long an alarm holds once tripped.
  final Duration holdTime;

  final DateTime Function() _clock;

  /// Record one hit from [key] and return whether it may proceed.
  Future<RateDecision> check(String key) async {
    final now = _clock();
    final existing = await store.get(key);

    // Still inside a prior alarm window?
    if (existing?.alarmUntil != null && existing!.alarmUntil!.isAfter(now)) {
      return RateBlocked(
        reason: BlockReason.inAlarm,
        retryAfter: existing.alarmUntil!.difference(now),
      );
    }

    // Decide which window we're in.
    final PikeRecord rec;
    if (existing == null ||
        existing.alarmUntil != null || // alarm just expired -> reset
        now.difference(existing.windowStart) >= samplingWindow) {
      rec = PikeRecord(windowStart: now, count: 1);
    } else {
      existing.count += 1;
      rec = existing;
    }

    if (rec.count > maxHitsPerWindow) {
      rec.alarmUntil = now.add(holdTime);
      await store.put(key, rec);
      return RateBlocked(
        reason: BlockReason.overThreshold,
        retryAfter: holdTime,
      );
    }

    await store.put(key, rec);
    return const RateAllow();
  }

  /// Inspect the current record for [key] without recording a hit.
  /// Returns `null` if the source has no tracked state.
  Future<PikeRecord?> peek(String key) => store.get(key);

  /// Clear all tracked state. Useful in tests / RPC `reset` calls.
  Future<void> reset() => store.clear();
}
