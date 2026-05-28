import 'dart:io';

import 'endpoint.dart';
import 'stream_transport_base.dart';

/// Default idle time after which a pooled outbound TCP connection is
/// closed.
const Duration tcpDefaultIdleTimeout = streamDefaultIdleTimeout;

/// Hard cap on a single SIP message on a TCP transport.
const int tcpMaxMessageBytes = streamDefaultMaxMessageBytes;

/// SIP-over-TCP transport (RFC 3261 §18.2).
///
/// Listens on `bindAddress:bindPort` and accepts inbound connections.
/// Outbound [send] calls dial the destination on demand and cache the
/// resulting connection in a per-peer map keyed by `host:port`. Each
/// connection is fed through a `SipStreamFramer` so messages whose
/// header block + Content-Length-declared body straddle multiple TCP
/// segments are reassembled before parsing.
final class TcpSipTransport extends StreamSipTransportBase {
  TcpSipTransport({
    required this.bindAddress,
    required this.bindPort,
    super.idleTimeout = tcpDefaultIdleTimeout,
    super.maxMessageBytes = tcpMaxMessageBytes,
  });

  final InternetAddress bindAddress;
  final int bindPort;

  @override
  TransportProtocol get protocol => TransportProtocol.tcp;

  @override
  Future<StreamServerHandle> bindServer() async {
    final s = await ServerSocket.bind(bindAddress, bindPort);
    return StreamServerHandle(
      address: s.address,
      port: s.port,
      connections: s,
      close: s.close,
    );
  }

  @override
  Future<Socket> connectOutbound(InternetAddress address, int port) =>
      Socket.connect(address, port);
}
