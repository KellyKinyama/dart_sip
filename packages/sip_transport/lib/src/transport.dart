import 'dart:async';

import 'endpoint.dart';
import 'inbound.dart';

/// Transport-layer abstraction. All concrete transports (UDP, TCP, TLS,
/// WS) implement this so the router / proxy code above is transport-
/// agnostic.
abstract interface class SipTransport {
  /// Bind sockets and begin receiving. Idempotent: calling [start] twice
  /// throws [StateError].
  Future<void> start();

  /// Stop receiving and release sockets. Safe to call multiple times.
  Future<void> close();

  /// Inbound parsed messages. Single-subscription on the simple impl;
  /// wrap with `asBroadcastStream()` if you need multiple listeners.
  Stream<InboundSipMessage> get incoming;

  /// Stream of transport-level errors (parse failures, truncated
  /// datagrams, etc.). These do not terminate [incoming].
  Stream<TransportEvent> get events;

  /// Send raw [bytes] to [destination]. For UDP this is a single
  /// datagram. Throws if the message is larger than the transport can
  /// carry in one PDU (UDP: typically 1300 byte target per RFC 3261
  /// §18.1.1, but we allow up to MTU; caller picks).
  Future<void> send(List<int> bytes, Endpoint destination);

  /// Address the transport is bound to.
  Endpoint get localEndpoint;
}

/// Non-fatal transport-layer event surfaced via [SipTransport.events].
sealed class TransportEvent {
  const TransportEvent(this.at);
  final DateTime at;
}

final class TransportParseError extends TransportEvent {
  TransportParseError({
    required this.source,
    required this.error,
    required this.bytesReceived,
    DateTime? at,
  }) : super(at ?? DateTime.now());

  final Endpoint source;
  final Object error;
  final int bytesReceived;

  @override
  String toString() =>
      'TransportParseError(from=$source, bytes=$bytesReceived, $error)';
}

final class TransportSendShortWrite extends TransportEvent {
  TransportSendShortWrite({
    required this.destination,
    required this.intended,
    required this.written,
    DateTime? at,
  }) : super(at ?? DateTime.now());

  final Endpoint destination;
  final int intended;
  final int written;

  @override
  String toString() =>
      'TransportSendShortWrite(to=$destination, $written/$intended)';
}
