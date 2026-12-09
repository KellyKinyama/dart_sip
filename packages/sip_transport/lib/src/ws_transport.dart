import 'dart:io';

import 'endpoint.dart';
import 'guarded_http_server.dart';
import 'websocket_transport_base.dart';

/// SIP-over-WebSocket transport (RFC 7118, scheme `ws://`).
final class WsSipTransport extends WebSocketSipTransportBase {
  WsSipTransport({
    required this.bindAddress,
    required this.bindPort,
    super.maxMessageBytes,
  });

  final InternetAddress bindAddress;
  final int bindPort;

  @override
  TransportProtocol get protocol => TransportProtocol.ws;

  @override
  String get urlScheme => 'ws';

  @override
  Future<HttpServer> bindServer() =>
      bindGuardedHttpServer(bindAddress, bindPort);
}
