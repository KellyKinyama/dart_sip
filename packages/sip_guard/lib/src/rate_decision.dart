import 'package:meta/meta.dart';

/// Why a rate limiter blocked a request. Returned with
/// [RateDecision.blocked].
enum BlockReason {
  /// The current sample window exceeded the configured hit cap; the
  /// source has just entered alarm state.
  overThreshold,

  /// The source is currently in alarm state from a prior trip and
  /// is being held until `alarmUntil` elapses.
  inAlarm,
}

/// Outcome of a rate-limiter check.
sealed class RateDecision {
  const RateDecision();
}

/// The request may proceed.
@immutable
final class RateAllow extends RateDecision {
  const RateAllow();
}

/// The request must be dropped.
@immutable
final class RateBlocked extends RateDecision {
  const RateBlocked({required this.reason, required this.retryAfter});

  /// Why the block fired.
  final BlockReason reason;

  /// How long the caller should wait before retrying. For
  /// [BlockReason.overThreshold] this is the remaining hold time
  /// (alarm just entered); for [BlockReason.inAlarm] it's the time
  /// left on an existing alarm.
  final Duration retryAfter;

  @override
  String toString() => 'RateBlocked(reason: $reason, retryAfter: $retryAfter)';
}
