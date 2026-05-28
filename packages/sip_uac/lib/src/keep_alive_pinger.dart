import 'dart:async';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'outbound_request.dart';
import 'transactional_uac_runner.dart';

/// Outbound-style OPTIONS keep-alive probe (RFC 5626 §4.4.1 / §4.4.2).
///
/// Periodically issues a SIP OPTIONS request to [destination] through
/// [runner]'s managed non-INVITE client transaction (so Timer F
/// timeouts and transport-send failures surface uniformly) and emits
/// one [KeepAliveEvent] per probe on [events].
///
/// The pinger is intentionally policy-free: it does not declare a
/// flow dead. It exposes [consecutiveFailures] and lets the caller
/// decide when to tear the flow down and re-establish it (§4.4.1
/// pings are advisory; only the application knows the flow lifecycle).
final class KeepAlivePinger {
  KeepAlivePinger({
    required this.runner,
    required this.targetUri,
    required this.destination,
    required this.from,
    this.interval = const Duration(seconds: 30),
    Stream<void>? tickSource,
  }) : _tickSource = tickSource;

  final TransactionalUacRunner runner;
  final SipUri targetUri;
  final Endpoint destination;
  final NameAddr from;
  final Duration interval;
  final Stream<void>? _tickSource;

  final _events = StreamController<KeepAliveEvent>.broadcast();
  Timer? _timer;
  StreamSubscription<void>? _tickSub;
  int _consecutiveFailures = 0;
  bool _running = false;
  bool _closed = false;

  /// Number of consecutive probes that have failed without a
  /// success in between. Reset to zero on every successful probe.
  int get consecutiveFailures => _consecutiveFailures;

  /// One [KeepAliveEvent] per probe outcome.
  Stream<KeepAliveEvent> get events => _events.stream;

  /// Begin probing. Idempotent.
  void start() {
    if (_running || _closed) return;
    _running = true;
    final tick = _tickSource;
    if (tick != null) {
      _tickSub = tick.listen((_) {
        unawaited(_probe());
      });
    } else {
      _timer = Timer.periodic(interval, (_) {
        unawaited(_probe());
      });
    }
  }

  /// Issue a probe immediately without waiting for the next tick.
  /// Safe to call alongside [start].
  Future<void> probeNow() => _probe();

  /// Stop probing and close the [events] stream.
  Future<void> stop() async {
    _running = false;
    _closed = true;
    _timer?.cancel();
    _timer = null;
    await _tickSub?.cancel();
    _tickSub = null;
    if (!_events.isClosed) await _events.close();
  }

  Future<void> _probe() async {
    if (!_running) return;
    final req = OutboundRequest(
      method: 'OPTIONS',
      requestUri: targetUri,
      from: from,
      to: NameAddr(uri: targetUri, hasAngleBrackets: true),
    );
    try {
      final handle = await runner.send(req, destination);
      final response = await handle.finalResponse;
      _consecutiveFailures = 0;
      _emit(KeepAliveAlive(response));
    } catch (e) {
      _consecutiveFailures++;
      _emit(KeepAliveFailed(e, _consecutiveFailures));
    }
  }

  void _emit(KeepAliveEvent event) {
    if (!_events.isClosed) _events.add(event);
  }
}

/// One probe outcome from a [KeepAlivePinger].
@immutable
sealed class KeepAliveEvent {
  const KeepAliveEvent();
}

/// The probe got a final response (any 2xx-6xx). The pinger does not
/// gate on the status code — even a `503 Service Unavailable` is
/// evidence that the peer is reachable.
final class KeepAliveAlive extends KeepAliveEvent {
  const KeepAliveAlive(this.response);
  final SipResponse response;
}

/// The probe failed: Timer F, transport send failure, or any other
/// exception raised by the underlying request handle.
final class KeepAliveFailed extends KeepAliveEvent {
  const KeepAliveFailed(this.error, this.consecutiveFailures);
  final Object error;
  final int consecutiveFailures;
}
