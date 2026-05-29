import 'dart:async';

import 'package:sip_transaction/sip_transaction.dart';

import 'destination.dart';

/// Outcome of one OPTIONS probe. `success` for any 2xx (or, per
/// RFC 3261 §11.2, anything other than 408/timeout/network error
/// at the operator's discretion — we keep it strict at 2xx).
enum ProbeResult { success, failure }

/// Sends one OPTIONS probe to [destination]. Implementations are
/// expected to invoke the SIP stack (transaction layer or raw send)
/// and resolve the future with the probe outcome. Timeouts MUST
/// resolve to [ProbeResult.failure] (never throw / never hang).
typedef ProbeSender = Future<ProbeResult> Function(Destination destination);

/// Periodically probes every destination via [ProbeSender] and flips
/// `healthy` on or off based on consecutive run-length thresholds.
///
/// A destination becomes unhealthy after [failureThreshold]
/// consecutive failures and healthy again after [successThreshold]
/// consecutive successes. Defaults (3 / 1) mirror common load
/// balancer behaviour.
final class OptionsProber {
  OptionsProber({
    required Iterable<Destination> destinations,
    required ProbeSender probe,
    required Scheduler scheduler,
    this.interval = const Duration(seconds: 30),
    this.failureThreshold = 3,
    this.successThreshold = 1,
  }) : assert(failureThreshold > 0),
       assert(successThreshold > 0),
       _destinations = List<Destination>.unmodifiable(destinations),
       _probe = probe,
       _scheduler = scheduler {
    for (final d in _destinations) {
      _state[d] = _Counters();
    }
  }

  final List<Destination> _destinations;
  final ProbeSender _probe;
  final Scheduler _scheduler;
  final Duration interval;
  final int failureThreshold;
  final int successThreshold;

  final Map<Destination, _Counters> _state = <Destination, _Counters>{};
  ScheduledTask? _task;
  bool _running = false;
  bool _busy = false;

  /// Begins the periodic probe cycle. Safe to call once; further
  /// calls are no-ops.
  void start() {
    if (_running) return;
    _running = true;
    _arm();
  }

  /// Cancels the next scheduled cycle. In-flight probes are not
  /// awaited but their results will still flow through (and may
  /// flip flags) when they complete.
  void stop() {
    _running = false;
    _task?.cancel();
    _task = null;
  }

  /// Run one probe round immediately, ignoring the scheduler. Useful
  /// for tests and operator-triggered re-probes.
  Future<void> probeOnce() async {
    if (_busy) return;
    _busy = true;
    try {
      await Future.wait(_destinations.map(_probeOne), eagerError: false);
    } finally {
      _busy = false;
    }
  }

  void _arm() {
    if (!_running) return;
    _task = _scheduler.schedule(interval, () async {
      await probeOnce();
      _arm();
    });
  }

  Future<void> _probeOne(Destination d) async {
    ProbeResult result;
    try {
      result = await _probe(d);
    } on Object {
      result = ProbeResult.failure;
    }
    final c = _state[d]!;
    if (result == ProbeResult.success) {
      c.failures = 0;
      c.successes++;
      if (!d.healthy && c.successes >= successThreshold) {
        d.healthy = true;
      }
    } else {
      c.successes = 0;
      c.failures++;
      if (d.healthy && c.failures >= failureThreshold) {
        d.healthy = false;
      }
    }
  }
}

final class _Counters {
  int successes = 0;
  int failures = 0;
}
