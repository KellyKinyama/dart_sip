import 'dart:math';

import 'package:meta/meta.dart';

import 'message_context.dart';

/// Endpoint candidate inside a [DispatcherGroup]. `host` is a literal
/// IP or hostname; `port` and `transport` default to UDP / 5060 when
/// emitted as a [ForwardAction].
@immutable
final class DispatcherEndpoint {
  const DispatcherEndpoint({
    required this.host,
    this.port,
    this.transport,
    this.weight = 1,
  });
  final String host;
  final int? port;
  final String? transport;
  final int weight;
}

/// Strategy for picking the next endpoint inside a [DispatcherGroup].
enum DispatchStrategy {
  /// Cycle through endpoints in declaration order.
  roundRobin,

  /// Pick uniformly at random (weights ignored).
  random,

  /// Hash the Call-ID modulo the endpoint count — stable per dialog.
  callIdHash,
}

/// A named set of next-hop candidates the script can target via
/// `dispatch(GROUP_ID)`. Selection is performed at evaluation time.
final class DispatcherGroup {
  DispatcherGroup({
    required this.id,
    required List<DispatcherEndpoint> endpoints,
    this.strategy = DispatchStrategy.roundRobin,
    Random? random,
  }) : _endpoints = List.unmodifiable(endpoints),
       _random = random ?? Random() {
    if (endpoints.isEmpty) {
      throw ArgumentError.value(endpoints, 'endpoints', 'must not be empty');
    }
  }

  final int id;
  final DispatchStrategy strategy;
  final List<DispatcherEndpoint> _endpoints;
  final Random _random;
  int _rrCursor = 0;

  int get length => _endpoints.length;
  List<DispatcherEndpoint> get endpoints => _endpoints;

  /// Pick the next endpoint per [strategy].
  DispatcherEndpoint next(MessageContext ctx) {
    switch (strategy) {
      case DispatchStrategy.roundRobin:
        final i = _rrCursor % _endpoints.length;
        _rrCursor = (_rrCursor + 1) & 0x3FFFFFFF;
        return _endpoints[i];
      case DispatchStrategy.random:
        return _endpoints[_random.nextInt(_endpoints.length)];
      case DispatchStrategy.callIdHash:
        final cid = ctx.request.callId ?? '';
        final h = cid.hashCode.toUnsigned(32);
        return _endpoints[h % _endpoints.length];
    }
  }
}
