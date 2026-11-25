import 'dart:async';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'registrar.dart';

/// Glue between a [SipTransport] and a [Registrar].
///
/// Subscribes to `transport.incoming`, dispatches REGISTER requests to
/// `registrar.handle`, and writes the response bytes back to the
/// originating endpoint (symmetric response routing — fine for UDP and
/// matches RFC 3581 for proxy-style returns).
///
/// Non-REGISTER requests are delegated to [onNonRegister] if provided;
/// otherwise the registrar's built-in `405 Method Not Allowed` reply is
/// returned. Responses inbound to the registrar are silently ignored —
/// a registrar is a UAS, it does not consume responses.
final class RegistrarRunner {
  RegistrarRunner({
    required this.transport,
    required this.registrar,
    Future<void> Function(InboundSipMessage inbound)? onNonRegister,
    void Function(Object error, StackTrace stack)? onError,
  }) : _onNonRegister = onNonRegister,
       _onError = onError;

  final SipTransport transport;
  final Registrar registrar;
  final Future<void> Function(InboundSipMessage inbound)? _onNonRegister;
  final void Function(Object, StackTrace)? _onError;

  StreamSubscription<InboundSipMessage>? _sub;
  var _running = false;

  bool get isRunning => _running;

  Future<void> start() async {
    if (_running) throw StateError('RegistrarRunner already running');
    _running = true;
    _sub = transport.incoming.listen(_dispatch);
  }

  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    await _sub?.cancel();
    _sub = null;
  }

  Future<void> _dispatch(InboundSipMessage inbound) async {
    try {
      final msg = inbound.message;
      if (msg is! SipRequest) return; // ignore responses
      if (msg.method != 'REGISTER' && _onNonRegister != null) {
        await _onNonRegister(inbound);
        return;
      }
      final bytes = await registrar.handle(msg, source: inbound.source);
      await transport.send(bytes, inbound.source);
    } catch (e, st) {
      _onError?.call(e, st);
    }
  }
}
