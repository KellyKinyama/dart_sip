import 'dart:io';

import 'package:meta/meta.dart';

/// SIP transport protocols (RFC 3261 §18 + RFC 7118 for WS / WSS).
enum TransportProtocol {
  udp('UDP', 5060),
  tcp('TCP', 5060),
  tls('TLS', 5061),
  ws('WS', 80),
  wss('WSS', 443);

  const TransportProtocol(this.token, this.defaultPort);

  /// Upper-case token used in Via sent-protocol (`SIP/2.0/UDP` etc.).
  final String token;

  /// IANA-assigned default port.
  final int defaultPort;
}

/// An addressable SIP peer at a single transport.
@immutable
final class Endpoint {
  const Endpoint({
    required this.address,
    required this.port,
    required this.protocol,
  });

  final InternetAddress address;
  final int port;
  final TransportProtocol protocol;

  /// `true` when this endpoint's address literal is an IPv6 address.
  bool get isIPv6 => address.type == InternetAddressType.IPv6;

  @override
  bool operator ==(Object other) =>
      other is Endpoint &&
      other.address == address &&
      other.port == port &&
      other.protocol == protocol;

  @override
  int get hashCode => Object.hash(address, port, protocol);

  @override
  String toString() {
    final host = isIPv6 ? '[${address.address}]' : address.address;
    return '${protocol.token.toLowerCase()}://$host:$port';
  }
}
