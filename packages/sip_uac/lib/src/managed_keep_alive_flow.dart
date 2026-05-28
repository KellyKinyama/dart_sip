import 'dart:async';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'keep_alive_pinger.dart';
import 'outbound_flow_recovery.dart';
import 'transactional_uac_runner.dart';

/// Bundles the three moving parts of RFC 5626 §4.4 outbound flow
/// management into one object: a [KeepAlivePinger] (OPTIONS probes),
/// an [OutboundFlowRecovery] latch (fires once per dead-flow
/// episode), and the recovery action itself
/// (`transport.dropConnection(destination)` so the next outbound
/// send dials a fresh socket).
///
/// Restricting [transport] to [StreamSipTransportBase] makes "I
/// accidentally wired this to UDP" a compile error; only stream
/// transports have a pooled connection to drop.
final class ManagedKeepAliveFlow {
  ManagedKeepAliveFlow({
    required this.runner,
    required this.transport,
    required this.destination,
    required this.targetUri,
    required this.from,
    this.interval = const Duration(seconds: 30),
    this.failureThreshold = 2,
    Stream<void>? tickSource,
  })  : _tickSource = tickSource,
        assert(failureThreshold >= 1, 'failureThreshold must be >= 1') {
    pinger = KeepAlivePinger(
      runner: runner,
      targetUri: targetUri,
      destination: destination,
      from: from,
      interval: interval,
      tickSource: _tickSource,
    );
    recovery = OutboundFlowRecovery(
      pinger: pinger,
      threshold: failureThreshold,
      recover: _onFlowDead,
    );
  }

  final TransactionalUacRunner runner;
  final StreamSipTransportBase transport;
  final Endpoint destination;
  final SipUri targetUri;
  final NameAddr from;
  final Duration interval;
  final int failureThreshold;
  final Stream<void>? _tickSource;

  late final KeepAlivePinger pinger;
  late final OutboundFlowRecovery recovery;

  int _flowDrops = 0;
  bool _started = false;
  bool _stopped = false;

  /// Number of times the recovery action has actually dropped a pooled
  /// connection. May be lower than [OutboundFlowRecovery.recoveryCount]
  /// if the pool entry was already gone when recovery fired.
  int get flowDrops => _flowDrops;

  /// Begin probing and listening for failures. Idempotent.
  void start() {
    if (_started || _stopped) return;
    _started = true;
    recovery.start();
    pinger.start();
  }

  /// Stop probing and detach the recovery listener. The supplied
  /// [transport] and [runner] are left untouched.
  Future<void> stop() async {
    _stopped = true;
    await recovery.stop();
    await pinger.stop();
  }

  Future<void> _onFlowDead() async {
    if (transport.dropConnection(destination)) {
      _flowDrops++;
    }
  }
}
