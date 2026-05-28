import 'dart:async';

import 'package:sip_transport/sip_transport.dart';

import 'router.dart';
import 'routing_action.dart';

/// Glue layer: subscribes to a [SipTransport] and dispatches each
/// inbound message to a [Router], then executes the returned actions
/// against the transport.
final class SipProxyRunner {
  SipProxyRunner({
    required this.transport,
    required this.router,
    void Function(DropAction action, InboundSipMessage message)? onDrop,
    void Function(Object error, StackTrace stack)? onRouterError,
  }) : _onDrop = onDrop,
       _onRouterError = onRouterError;

  final SipTransport transport;
  final Router router;
  final void Function(DropAction, InboundSipMessage)? _onDrop;
  final void Function(Object, StackTrace)? _onRouterError;

  StreamSubscription<InboundSipMessage>? _sub;
  var _running = false;

  bool get isRunning => _running;

  Future<void> start() async {
    if (_running) throw StateError('SipProxyRunner already running');
    _running = true;
    _sub = transport.incoming.listen(_handle);
  }

  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    await _sub?.cancel();
    _sub = null;
  }

  Future<void> _handle(InboundSipMessage message) async {
    final List<RoutingAction> actions;
    try {
      actions = await router.route(message);
    } catch (e, st) {
      _onRouterError?.call(e, st);
      return;
    }
    for (final action in actions) {
      switch (action) {
        case ForwardAction():
          await _send(action.bytes, action.destination);
        case ReplyAction():
          await _send(action.bytes, action.destination);
        case ForkAction():
          for (final branch in action.branches) {
            await _send(branch.bytes, branch.destination);
          }
        case DropAction():
          _onDrop?.call(action, message);
      }
    }
  }

  Future<void> _send(List<int> bytes, Endpoint destination) async {
    try {
      await transport.send(bytes, destination);
    } catch (e, st) {
      _onRouterError?.call(e, st);
    }
  }
}
