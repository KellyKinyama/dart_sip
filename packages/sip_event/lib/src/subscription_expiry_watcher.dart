import 'package:meta/meta.dart';

import 'subscription.dart';
import 'subscription_state.dart';
import 'subscription_store.dart';

/// Result of a single [SubscriptionExpiryWatcher.tick] pass.
@immutable
final class ExpiryTickResult {
  const ExpiryTickResult({required this.expired, required this.swept});

  /// Subscriptions whose `expiresAt` passed on this tick and that
  /// were flipped to [SubscriptionStateKind.terminated] with
  /// `reason=timeout`. The caller should emit a final NOTIFY for each
  /// (RFC 6665 §4.4.1: server-initiated termination MUST send a
  /// terminating NOTIFY before forgetting the dialog).
  final List<Subscription> expired;

  /// Number of already-terminated rows that were removed from the
  /// store on this tick. Terminated rows are kept for [retention]
  /// after their `expiresAt` so the watcher can still find them when
  /// the terminating NOTIFY's response (or its retransmissions)
  /// lands.
  final int swept;
}

/// Scheduler-agnostic expiry / sweep pass over a [SubscriptionStore].
///
/// The watcher does NOT own a [Timer] itself — callers drive it by
/// calling [tick] on whatever cadence makes sense (typically once per
/// second from a transport-owned scheduler). This keeps the watcher
/// trivially testable and keeps `dart:async` `Timer` use out of the
/// event package (no architecture allowlist entry needed).
final class SubscriptionExpiryWatcher {
  SubscriptionExpiryWatcher({
    required this.store,
    this.retention = const Duration(seconds: 32),
  });

  final SubscriptionStore store;

  /// How long terminated rows linger in the store before sweep
  /// removes them. RFC 6665 §4.4.1 expects the notifier to retain
  /// enough state to retransmit the final NOTIFY across one
  /// transaction lifetime; 32 s (Timer F) is the common default.
  final Duration retention;

  Future<ExpiryTickResult> tick(DateTime now) async {
    final all = await store.listAll();
    final expired = <Subscription>[];
    for (final s in all) {
      if (s.state != SubscriptionStateKind.terminated &&
          !s.expiresAt.isAfter(now)) {
        final flipped = s.copyWith(
          state: SubscriptionStateKind.terminated,
          expiresAt: now,
        );
        await store.upsert(flipped);
        expired.add(flipped);
      }
    }
    final swept = await store.sweep(now.subtract(retention));
    return ExpiryTickResult(expired: expired, swept: swept);
  }
}
