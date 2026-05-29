import 'dart:io';

import 'endpoint.dart';
import 'stream_transport_base.dart';

/// Default idle time after which a pooled outbound TLS connection is
/// closed.
const Duration tlsDefaultIdleTimeout = streamDefaultIdleTimeout;

/// Hard cap on a single SIP message on a TLS transport.
const int tlsMaxMessageBytes = streamDefaultMaxMessageBytes;

/// Signature for an outbound-only bad-certificate callback. Mirrors
/// `dart:io`'s `SecureSocket.connect(..., onBadCertificate:)` hook.
typedef BadCertificateCallback = bool Function(X509Certificate cert);

/// SIP-over-TLS transport (RFC 3261 §26.2 + §18.2).
///
/// Identical lifecycle to [`TcpSipTransport`] — same stream-framing
/// pool, same idle close — but the underlying sockets are TLS-wrapped:
///
///   * The listening server is a [SecureServerSocket] bound with the
///     supplied [serverContext] (which must carry the server's
///     certificate and private key, e.g. via
///     `SecurityContext()..useCertificateChain(...)..usePrivateKey(...)`).
///   * Outbound dials use [SecureSocket.connect] with the optional
///     [clientContext] (defaulting to the platform trust store) and an
///     optional [onBadCertificate] hook for self-signed or pinned-cert
///     deployments.
///   * Set [requestClientCertificate] to advertise a CertificateRequest
///     in the handshake; set [requireClientCertificate] (which implies
///     `requestClientCertificate`) to additionally fail the handshake
///     when the peer omits or fails to validate one — the RFC 8120 /
///     RFC 5922-style mutual-TLS posture used for B2B SIP peering.
///
/// Endpoints surfaced from this transport carry [TransportProtocol.tls];
/// [send] rejects destinations stamped with any other protocol.
final class TlsSipTransport extends StreamSipTransportBase {
  TlsSipTransport({
    required this.bindAddress,
    required this.bindPort,
    required this.serverContext,
    this.clientContext,
    this.onBadCertificate,
    this.requestClientCertificate = false,
    this.requireClientCertificate = false,
    super.idleTimeout = tlsDefaultIdleTimeout,
    super.maxMessageBytes = tlsMaxMessageBytes,
  });

  final InternetAddress bindAddress;
  final int bindPort;
  final SecurityContext serverContext;
  final SecurityContext? clientContext;
  final BadCertificateCallback? onBadCertificate;
  final bool requestClientCertificate;
  final bool requireClientCertificate;

  @override
  TransportProtocol get protocol => TransportProtocol.tls;

  @override
  Future<StreamServerHandle> bindServer() async {
    final s = await SecureServerSocket.bind(
      bindAddress,
      bindPort,
      serverContext,
      requestClientCertificate:
          requestClientCertificate || requireClientCertificate,
      requireClientCertificate: requireClientCertificate,
    );
    return StreamServerHandle(
      address: s.address,
      port: s.port,
      connections: s.cast<Socket>(),
      close: s.close,
    );
  }

  @override
  Future<Socket> connectOutbound(InternetAddress address, int port) =>
      SecureSocket.connect(
        address,
        port,
        context: clientContext,
        onBadCertificate: onBadCertificate,
      );
}
