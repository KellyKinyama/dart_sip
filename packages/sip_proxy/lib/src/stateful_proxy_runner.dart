import 'dart:async';

import 'package:sip_transport/sip_transport.dart';

import 'stateful_proxy.dart';

/// Subscribes a [SipTransport]'s `incoming` stream to a [StatefulProxy]'s
/// `handleInbound`. Mirrors [SipProxyRunner] but defers to the proxy
/// (which itself defers to a `TransactionManager`) for dispatch.
final class StatefulProxyRunner {
  StatefulProxyRunner({
    required this.transport,
    required this.proxy,
    void Function(Object error, StackTrace stack)? onError,
  }) : _onError = onError;

  final SipTransport transport;
  final StatefulProxy proxy;
  final void Function(Object, StackTrace)? _onError;

  StreamSubscription<InboundSipMessage>? _sub;
  var _running = false;

  bool get isRunning => _running;

  Future<void> start() async {
    if (_running) throw StateError('StatefulProxyRunner already running');
    _running = true;
    _sub = transport.incoming.listen(_dispatch);
  }

  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    await _sub?.cancel();
    _sub = null;
    await proxy.transactionManager.shutdown();
  }

  Future<void> _dispatch(InboundSipMessage inbound) async {
    try {
      await proxy.handleInbound(inbound);
    } catch (e, st) {
      _onError?.call(e, st);
    }
  }
}
