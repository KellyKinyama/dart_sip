import 'dart:io';

import 'endpoint.dart';
import 'guarded_http_server.dart';
import 'tls_transport.dart' show BadCertificateCallback;
import 'websocket_transport_base.dart';

/// SIP-over-Secure-WebSocket transport (RFC 7118, scheme `wss://`).
///
/// Listens with [SecureServerSocket] under an `HttpServer`
/// ([bindGuardedHttpServer], which survives scanners that hang up). Outbound
/// dials use a custom [HttpClient] so the optional [onBadCertificate]
/// hook can authorize self-signed certificates in test / pinned-cert
/// deployments.
final class WssSipTransport extends WebSocketSipTransportBase {
  WssSipTransport({
    required this.bindAddress,
    required this.bindPort,
    required this.serverContext,
    this.clientContext,
    this.onBadCertificate,
    super.maxMessageBytes,
  });

  final InternetAddress bindAddress;
  final int bindPort;
  final SecurityContext serverContext;
  final SecurityContext? clientContext;
  final BadCertificateCallback? onBadCertificate;

  @override
  TransportProtocol get protocol => TransportProtocol.wss;

  @override
  String get urlScheme => 'wss';

  @override
  Future<HttpServer> bindServer() =>
      bindGuardedHttpServer(bindAddress, bindPort, context: serverContext);

  @override
  Future<WebSocket> connectClient(Endpoint dest) {
    final host = dest.isIPv6
        ? '[${dest.address.address}]'
        : dest.address.address;
    final client = HttpClient(context: clientContext);
    final cb = onBadCertificate;
    if (cb != null) {
      client.badCertificateCallback = (cert, _, __) => cb(cert);
    }
    return WebSocket.connect(
      '$urlScheme://$host:${dest.port}',
      protocols: const [sipWebSocketSubprotocol],
      customClient: client,
    );
  }
}
