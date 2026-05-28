import 'dart:async';
import 'dart:collection';

import 'package:sip_transport/sip_transport.dart';

/// UAS-side counterpart to `ManagedKeepAliveFlow`: a passive idle
/// watchdog for inbound pooled connections.
///
/// Whereas the UAC actively probes outbound flows with OPTIONS and
/// drops the pool entry on probe failure, the UAS cannot send
/// requests of its own — so it instead watches `transport.incoming`
/// for per-source liveness and, on each tick, drops any flow whose
/// last inbound message is older than [idleTimeout].
///
/// Restricting [transport] to [StreamSipTransportBase] makes "I
/// accidentally wired this to UDP" a compile error; only stream
/// transports have a pooled connection to drop.
final class InboundFlowWatchdog {
  InboundFlowWatchdog({
    required this.transport,
    this.idleTimeout = const Duration(seconds: 120),
    Duration? sweepInterval,
    Stream<void>? tickSource,
    DateTime Function()? clock,
  })  : sweepInterval = sweepInterval ?? (idleTimeout ~/ 2),
        _tickSource = tickSource,
        _clock = clock ?? DateTime.now,
        assert(idleTimeout > Duration.zero,
            'idleTimeout must be positive');

  final StreamSipTransportBase transport;
  final Duration idleTimeout;
  final Duration sweepInterval;
  final Stream<void>? _tickSource;
  final DateTime Function() _clock;

  final Map<Endpoint, DateTime> _lastSeen = <Endpoint, DateTime>{};
  StreamSubscription<InboundSipMessage>? _incomingSub;
  StreamSubscription<void>? _tickSub;
  bool _started = false;
  bool _stopped = false;
  int _flowDrops = 0;

  /// Number of times the watchdog has actually dropped a pooled
  /// connection.
  int get flowDrops => _flowDrops;

  /// Per-source endpoint last-seen timestamps; useful for tests and
  /// diagnostics.
  Map<Endpoint, DateTime> get lastSeen => UnmodifiableMapView(_lastSeen);

  void start() {
    if (_started || _stopped) return;
    _started = true;
    _incomingSub = transport.incoming.listen((m) {
      _lastSeen[m.source] = _clock();
    });
    final ticks = _tickSource ?? Stream<void>.periodic(sweepInterval);
    _tickSub = ticks.listen((_) => sweep());
  }

  Future<void> stop() async {
    _stopped = true;
    await _incomingSub?.cancel();
    await _tickSub?.cancel();
    _incomingSub = null;
    _tickSub = null;
  }

  /// Drop every pooled flow whose last inbound message is older than
  /// [idleTimeout]. Exposed (rather than purely tick-driven) so tests
  /// can drive sweeps deterministically.
  void sweep() {
    final now = _clock();
    final dead = <Endpoint>[];
    _lastSeen.forEach((ep, ts) {
      if (now.difference(ts) >= idleTimeout) dead.add(ep);
    });
    for (final ep in dead) {
      if (transport.dropConnection(ep)) _flowDrops++;
      _lastSeen.remove(ep);
    }
  }
}
