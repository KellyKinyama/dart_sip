import 'dart:convert';

import 'package:sip_store/sip_store.dart';

import 'rate_decision.dart';

/// Common contract for a single named traffic pipe. Different
/// algorithms ([TaildropPipe], [LeakyBucketPipe]) implement this
/// against their own per-pipe state types, all persisted through
/// the `sip_store` SPI.
abstract interface class PipeLimit {
  /// Pipe identifier (the storage key).
  String get name;

  /// Record one hit against this pipe and decide what to do with it.
  Future<RateDecision> check();

  /// Drop persisted state. Used by RPC `reset` paths and tests.
  Future<void> reset();
}

// ---------------------------------------------------------------------------
// Taildrop — fixed quota per fixed window
// ---------------------------------------------------------------------------

class TaildropState {
  TaildropState({required this.periodStart, required this.count});
  DateTime periodStart;
  int count;
}

/// JSON codec for [TaildropState] suitable for [JournaledStore].
final class TaildropStateCodec implements StoreCodec<TaildropState> {
  const TaildropStateCodec();

  @override
  String encode(TaildropState value) => jsonEncode(<String, Object?>{
    'ps': value.periodStart.microsecondsSinceEpoch,
    'c': value.count,
  });

  @override
  TaildropState decode(String text) {
    final m = jsonDecode(text) as Map<String, dynamic>;
    return TaildropState(
      periodStart: DateTime.fromMicrosecondsSinceEpoch(m['ps'] as int),
      count: m['c'] as int,
    );
  }
}

/// Hard-cap pipe: allow [limit] hits per [period]; drop everything
/// past the cap until the period rolls over.
final class TaildropPipe implements PipeLimit {
  TaildropPipe({
    required this.store,
    required this.name,
    required this.limit,
    required this.period,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       assert(limit > 0),
       assert(period > Duration.zero);

  final Store<String, TaildropState> store;
  @override
  final String name;
  final int limit;
  final Duration period;
  final DateTime Function() _clock;

  @override
  Future<RateDecision> check() async {
    final now = _clock();
    final existing = await store.get(name);
    final TaildropState state;
    if (existing == null || now.difference(existing.periodStart) >= period) {
      state = TaildropState(periodStart: now, count: 1);
    } else {
      existing.count += 1;
      state = existing;
    }
    if (state.count > limit) {
      // Don't persist the overage (avoid unbounded counter growth)
      // — just keep state at limit so subsequent calls still block
      // for the rest of the period.
      state.count = limit + 1;
      await store.put(name, state);
      final left = period - now.difference(state.periodStart);
      return RateBlocked(
        reason: BlockReason.overThreshold,
        retryAfter: left.isNegative ? Duration.zero : left,
      );
    }
    await store.put(name, state);
    return const RateAllow();
  }

  @override
  Future<void> reset() => store.delete(name);
}

// ---------------------------------------------------------------------------
// Leaky bucket — token bucket leaking at a fixed rate
// ---------------------------------------------------------------------------

class LeakyBucketState {
  LeakyBucketState({required this.tokens, required this.lastRefill});
  double tokens;
  DateTime lastRefill;
}

/// JSON codec for [LeakyBucketState] suitable for [JournaledStore].
final class LeakyBucketStateCodec implements StoreCodec<LeakyBucketState> {
  const LeakyBucketStateCodec();

  @override
  String encode(LeakyBucketState value) => jsonEncode(<String, Object?>{
    't': value.tokens,
    'r': value.lastRefill.microsecondsSinceEpoch,
  });

  @override
  LeakyBucketState decode(String text) {
    final m = jsonDecode(text) as Map<String, dynamic>;
    return LeakyBucketState(
      tokens: (m['t'] as num).toDouble(),
      lastRefill: DateTime.fromMicrosecondsSinceEpoch(m['r'] as int),
    );
  }
}

/// Smooth-rate pipe: bucket of [capacity] tokens, refilled at
/// [tokensPerSecond]. Each [check] consumes one token; if the bucket
/// has none left the request is blocked with `retryAfter` set to the
/// time required to accumulate one token.
final class LeakyBucketPipe implements PipeLimit {
  LeakyBucketPipe({
    required this.store,
    required this.name,
    required this.capacity,
    required this.tokensPerSecond,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       assert(capacity > 0),
       assert(tokensPerSecond > 0);

  final Store<String, LeakyBucketState> store;
  @override
  final String name;
  final double capacity;
  final double tokensPerSecond;
  final DateTime Function() _clock;

  @override
  Future<RateDecision> check() async {
    final now = _clock();
    final existing = await store.get(name);
    final state =
        existing ?? LeakyBucketState(tokens: capacity, lastRefill: now);

    final elapsedSec = now.difference(state.lastRefill).inMicroseconds / 1e6;
    final refill = elapsedSec * tokensPerSecond;
    state.tokens = (state.tokens + refill).clamp(0.0, capacity);
    state.lastRefill = now;

    if (state.tokens >= 1.0) {
      state.tokens -= 1.0;
      await store.put(name, state);
      return const RateAllow();
    }
    final missing = 1.0 - state.tokens;
    final waitSec = missing / tokensPerSecond;
    await store.put(name, state);
    return RateBlocked(
      reason: BlockReason.overThreshold,
      retryAfter: Duration(microseconds: (waitSec * 1e6).ceil()),
    );
  }

  @override
  Future<void> reset() => store.delete(name);
}
