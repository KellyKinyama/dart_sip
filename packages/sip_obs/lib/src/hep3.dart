import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// HEP3 chunk vendor id. `0x0000` is Generic / reserved per
/// <https://github.com/sipcapture/HEP/blob/master/docs/HEP3_Network_Protocol_Specification_REV_36.pdf>;
/// real captures from Homer agents use the same value.
const int hepGenericVendor = 0x0000;

/// HEP3 chunk type ids (vendor `0x0000`).
abstract final class HepChunk {
  static const int ipProtocolFamily = 0x0001; // u8: AF_INET=2, AF_INET6=10
  static const int ipProtocolId = 0x0002; // u8: 17=UDP, 6=TCP
  static const int ip4SrcAddr = 0x0003; // 4 bytes
  static const int ip4DstAddr = 0x0004; // 4 bytes
  static const int ip6SrcAddr = 0x0005; // 16 bytes
  static const int ip6DstAddr = 0x0006; // 16 bytes
  static const int srcPort = 0x0007; // u16
  static const int dstPort = 0x0008; // u16
  static const int timestampSec = 0x0009; // u32
  static const int timestampUsec = 0x000a; // u32
  static const int protocolType = 0x000b; // u8: 1=SIP
  static const int captureAgentId = 0x000c; // u32
  static const int authKey = 0x000e; // bytes
  static const int payload = 0x000f; // bytes
  static const int correlationId = 0x0011; // bytes (Call-ID)
}

/// HEP3 protocol-type values for chunk `0x000b`.
abstract final class HepProtocolType {
  static const int sip = 1;
  static const int xmpp = 2;
  static const int sdp = 3;
  static const int rtp = 4;
  static const int rtcp = 5;
}

/// IP transport ids for chunk `0x0002`.
abstract final class HepIpProtocol {
  static const int udp = 17;
  static const int tcp = 6;
  static const int sctp = 132;
}

/// Encodes a single HEP3 packet. Pure value-in / bytes-out.
final class Hep3Encoder {
  const Hep3Encoder({this.captureAgentId = 1, this.authKey});

  final int captureAgentId;
  final String? authKey;

  /// Encode a captured SIP packet. [src] and [dst] must be the same
  /// address family. [timestamp] defaults to the system clock; tests
  /// inject a fixed value.
  Uint8List encodeSip({
    required InternetAddress src,
    required int srcPort,
    required InternetAddress dst,
    required int dstPort,
    required int ipProtocol,
    required List<int> payload,
    DateTime? timestamp,
    String? correlationId,
  }) {
    if (src.type != dst.type) {
      throw ArgumentError(
        'src and dst must share an address family '
        '(got ${src.type} and ${dst.type})',
      );
    }
    final isV6 = src.type == InternetAddressType.IPv6;
    final ts = timestamp ?? DateTime.now().toUtc();
    final micros = ts.microsecondsSinceEpoch;
    final tsSec = micros ~/ 1000000;
    final tsUsec = micros % 1000000;

    final chunks = <Uint8List>[
      _u8(HepChunk.ipProtocolFamily, isV6 ? 10 : 2),
      _u8(HepChunk.ipProtocolId, ipProtocol),
      _bytes(isV6 ? HepChunk.ip6SrcAddr : HepChunk.ip4SrcAddr, src.rawAddress),
      _bytes(isV6 ? HepChunk.ip6DstAddr : HepChunk.ip4DstAddr, dst.rawAddress),
      _u16(HepChunk.srcPort, srcPort),
      _u16(HepChunk.dstPort, dstPort),
      _u32(HepChunk.timestampSec, tsSec),
      _u32(HepChunk.timestampUsec, tsUsec),
      _u8(HepChunk.protocolType, HepProtocolType.sip),
      _u32(HepChunk.captureAgentId, captureAgentId),
      if (authKey != null && authKey!.isNotEmpty)
        _bytes(HepChunk.authKey, utf8.encode(authKey!)),
      if (correlationId != null && correlationId.isNotEmpty)
        _bytes(HepChunk.correlationId, utf8.encode(correlationId)),
      _bytes(HepChunk.payload, payload),
    ];

    final bodyLen = chunks.fold<int>(0, (s, c) => s + c.length);
    final totalLen = 6 + bodyLen;
    final out = Uint8List(totalLen);
    final bd = ByteData.view(out.buffer);
    // "HEP3" magic
    out[0] = 0x48;
    out[1] = 0x45;
    out[2] = 0x50;
    out[3] = 0x33;
    bd.setUint16(4, totalLen);
    var off = 6;
    for (final c in chunks) {
      out.setRange(off, off + c.length, c);
      off += c.length;
    }
    return out;
  }

  Uint8List _u8(int type, int v) {
    final b = Uint8List(7);
    final bd = ByteData.view(b.buffer);
    bd.setUint16(0, hepGenericVendor);
    bd.setUint16(2, type);
    bd.setUint16(4, 7);
    b[6] = v & 0xff;
    return b;
  }

  Uint8List _u16(int type, int v) {
    final b = Uint8List(8);
    final bd = ByteData.view(b.buffer);
    bd.setUint16(0, hepGenericVendor);
    bd.setUint16(2, type);
    bd.setUint16(4, 8);
    bd.setUint16(6, v);
    return b;
  }

  Uint8List _u32(int type, int v) {
    final b = Uint8List(10);
    final bd = ByteData.view(b.buffer);
    bd.setUint16(0, hepGenericVendor);
    bd.setUint16(2, type);
    bd.setUint16(4, 10);
    bd.setUint32(6, v);
    return b;
  }

  Uint8List _bytes(int type, List<int> data) {
    final len = 6 + data.length;
    final b = Uint8List(len);
    final bd = ByteData.view(b.buffer);
    bd.setUint16(0, hepGenericVendor);
    bd.setUint16(2, type);
    bd.setUint16(4, len);
    b.setRange(6, len, data);
    return b;
  }
}

/// Send-side abstraction so [Hep3Emitter] can ship over UDP, TCP, or
/// a fake test sink. Real deployments will use a UDP socket.
typedef Hep3Sink = FutureOr<void> Function(Uint8List packet);

/// Stateful emitter: combines an encoder with a send sink. Failures
/// from [sink] are swallowed (observability MUST NOT take down the
/// caller); they're reported via the optional [onError] hook.
final class Hep3Emitter {
  Hep3Emitter({required this.sink, Hep3Encoder? encoder, this.onError})
    : encoder = encoder ?? const Hep3Encoder();

  final Hep3Encoder encoder;
  final Hep3Sink sink;
  final void Function(Object error, StackTrace stack)? onError;

  Future<void> emitSip({
    required InternetAddress src,
    required int srcPort,
    required InternetAddress dst,
    required int dstPort,
    required int ipProtocol,
    required List<int> payload,
    DateTime? timestamp,
    String? correlationId,
  }) async {
    final Uint8List packet;
    try {
      packet = encoder.encodeSip(
        src: src,
        srcPort: srcPort,
        dst: dst,
        dstPort: dstPort,
        ipProtocol: ipProtocol,
        payload: payload,
        timestamp: timestamp,
        correlationId: correlationId,
      );
    } on Object catch (e, s) {
      onError?.call(e, s);
      return;
    }
    try {
      await sink(packet);
    } on Object catch (e, s) {
      onError?.call(e, s);
    }
  }
}

/// Convenience factory: a [Hep3Sink] backed by a UDP socket sending
/// every packet to a fixed `(host, port)`. The socket is owned by
/// the caller — close it via [RawDatagramSocket.close] on shutdown.
Hep3Sink udpHep3Sink(RawDatagramSocket socket, InternetAddress host, int port) {
  return (packet) {
    socket.send(packet, host, port);
  };
}
