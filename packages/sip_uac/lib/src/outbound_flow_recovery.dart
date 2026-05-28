import 'dart:async';

import 'keep_alive_pinger.dart';

/// Bridges a [KeepAlivePinger]'s outcome stream to a flow-recovery
/// action (RFC 5626 §4.4.1).
///
/// When the pinger reports [threshold] consecutive failures, the
/// supplied [recover] callback fires exactly once. It typically tears
/// down the presumed-dead connection (e.g.
/// `transport.dropConnection(dest)`) so the next outbound send dials a
/// fresh socket. Recovery is re-armed once the pinger reports another
/// success: a single dead flow cannot trigger an unbounded reconnect
/// storm.
///
/// This class is intentionally transport-agnostic and stateless beyond
/// the "armed / fired" latch — wiring it to a specific transport is
/// the caller's job.
final class OutboundFlowRecovery {
  OutboundFlowRecovery({
    required this.pinger,
    required Future<void> Function() recover,
    this.threshold = 2,
  }) : _recover = recover {
    if (threshold < 1) {
      throw ArgumentError.value(threshold, 'threshold', 'must be >= 1');
    }
  }

  final KeepAlivePinger pinger;
  final int threshold;
  final Future<void> Function() _recover;

  StreamSubscription<KeepAliveEvent>? _sub;
  bool _fired = false;
  int _recoveryCount = 0;

  /// Number of times [recover] has run since this object was created.
  int get recoveryCount => _recoveryCount;

  /// Begin observing [pinger]'s events. Idempotent.
  void start() {
    _sub ??= pinger.events.listen(_onEvent);
  }

  /// Stop observing. Does not stop the underlying pinger.
  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
  }

  void _onEvent(KeepAliveEvent event) {
    switch (event) {
      case KeepAliveAlive():
        _fired = false;
      case KeepAliveFailed(:final consecutiveFailures):
        if (!_fired && consecutiveFailures >= threshold) {
          _fired = true;
          _recoveryCount++;
          unawaited(_recover());
        }
    }
  }
}
