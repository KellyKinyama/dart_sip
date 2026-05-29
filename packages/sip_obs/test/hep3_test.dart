import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_obs/sip_obs.dart';
import 'package:test/test.dart';

void main() {
  group('Hep3Encoder', () {
    const sipWire =
        'OPTIONS sip:carol@chicago.com SIP/2.0\r\n'
        'Via: SIP/2.0/UDP pc33.atlanta.com;branch=z9hG4bKhjhs8ass877\r\n'
        'Max-Forwards: 70\r\n'
        'To: <sip:carol@chicago.com>\r\n'
        'From: Alice <sip:alice@atlanta.com>;tag=1928301774\r\n'
        'Call-ID: a84b4c76e66710\r\n'
        'CSeq: 63104 OPTIONS\r\n'
        'Content-Length: 0\r\n'
        '\r\n';
    final payload = utf8.encode(sipWire);

    test('encodes a valid HEP3 frame for IPv4/UDP', () {
      const enc = Hep3Encoder(captureAgentId: 42, authKey: 'secret');
      final pkt = enc.encodeSip(
        src: InternetAddress('203.0.113.7'),
        srcPort: 32011,
        dst: InternetAddress('198.51.100.1'),
        dstPort: 5060,
        ipProtocol: HepIpProtocol.udp,
        payload: payload,
        timestamp: DateTime.utc(
          2026,
          5,
          29,
          12,
          0,
          0,
        ).add(const Duration(microseconds: 123456)),
        correlationId: 'a84b4c76e66710',
      );
      // Magic + length header.
      expect(pkt.sublist(0, 4), equals([0x48, 0x45, 0x50, 0x33]));
      final declared = ByteData.view(pkt.buffer).getUint16(4);
      expect(declared, pkt.length);

      final chunks = _parseChunks(pkt);
      expect(chunks[HepChunk.ipProtocolFamily]!.single, 2);
      expect(chunks[HepChunk.ipProtocolId]!.single, HepIpProtocol.udp);
      expect(chunks[HepChunk.ip4SrcAddr], [203, 0, 113, 7]);
      expect(chunks[HepChunk.ip4DstAddr], [198, 51, 100, 1]);
      expect(_u16(chunks[HepChunk.srcPort]!), 32011);
      expect(_u16(chunks[HepChunk.dstPort]!), 5060);
      expect(chunks[HepChunk.protocolType]!.single, HepProtocolType.sip);
      expect(_u32(chunks[HepChunk.captureAgentId]!), 42);
      expect(utf8.decode(chunks[HepChunk.authKey]!), 'secret');
      expect(utf8.decode(chunks[HepChunk.correlationId]!), 'a84b4c76e66710');
      expect(chunks[HepChunk.payload], payload);

      // Timestamp split into seconds + microseconds.
      final expectedMicros = DateTime.utc(
        2026,
        5,
        29,
        12,
        0,
        0,
      ).add(const Duration(microseconds: 123456)).microsecondsSinceEpoch;
      expect(_u32(chunks[HepChunk.timestampSec]!), expectedMicros ~/ 1000000);
      expect(_u32(chunks[HepChunk.timestampUsec]!), expectedMicros % 1000000);
    });

    test('encodes IPv6 with the IPv6 chunk types', () {
      const enc = Hep3Encoder();
      final pkt = enc.encodeSip(
        src: InternetAddress('2001:db8::1'),
        srcPort: 5060,
        dst: InternetAddress('2001:db8::2'),
        dstPort: 5060,
        ipProtocol: HepIpProtocol.udp,
        payload: payload,
      );
      final chunks = _parseChunks(pkt);
      expect(chunks[HepChunk.ipProtocolFamily]!.single, 10);
      expect(chunks.containsKey(HepChunk.ip6SrcAddr), isTrue);
      expect(chunks.containsKey(HepChunk.ip6DstAddr), isTrue);
      expect(chunks.containsKey(HepChunk.ip4SrcAddr), isFalse);
    });

    test('rejects mismatched address families', () {
      const enc = Hep3Encoder();
      expect(
        () => enc.encodeSip(
          src: InternetAddress('10.0.0.1'),
          srcPort: 5060,
          dst: InternetAddress('2001:db8::1'),
          dstPort: 5060,
          ipProtocol: HepIpProtocol.udp,
          payload: payload,
        ),
        throwsArgumentError,
      );
    });

    test('omits authKey and correlationId chunks when empty', () {
      const enc = Hep3Encoder();
      final pkt = enc.encodeSip(
        src: InternetAddress('127.0.0.1'),
        srcPort: 1,
        dst: InternetAddress('127.0.0.1'),
        dstPort: 2,
        ipProtocol: HepIpProtocol.udp,
        payload: payload,
      );
      final chunks = _parseChunks(pkt);
      expect(chunks.containsKey(HepChunk.authKey), isFalse);
      expect(chunks.containsKey(HepChunk.correlationId), isFalse);
    });
  });

  group('Hep3Emitter', () {
    test('encode failure is reported and does not throw', () async {
      Object? caught;
      final emitter = Hep3Emitter(
        sink: (_) => fail('sink should not be reached'),
        onError: (e, _) => caught = e,
      );
      await emitter.emitSip(
        src: InternetAddress('10.0.0.1'),
        srcPort: 5060,
        dst: InternetAddress('2001:db8::1'),
        dstPort: 5060,
        ipProtocol: HepIpProtocol.udp,
        payload: const <int>[1, 2, 3],
      );
      expect(caught, isA<ArgumentError>());
    });

    test('sink failure is swallowed and reported', () async {
      Object? caught;
      final emitter = Hep3Emitter(
        sink: (_) => throw const SocketException('down'),
        onError: (e, _) => caught = e,
      );
      await emitter.emitSip(
        src: InternetAddress('10.0.0.1'),
        srcPort: 5060,
        dst: InternetAddress('10.0.0.2'),
        dstPort: 5060,
        ipProtocol: HepIpProtocol.udp,
        payload: const <int>[1, 2, 3],
      );
      expect(caught, isA<SocketException>());
    });
  });
}

// ---- tiny parser used only by these tests ----
Map<int, Uint8List> _parseChunks(Uint8List pkt) {
  final out = <int, Uint8List>{};
  var off = 6;
  final bd = ByteData.view(pkt.buffer);
  while (off + 6 <= pkt.length) {
    final type = bd.getUint16(off + 2);
    final len = bd.getUint16(off + 4);
    out[type] = pkt.sublist(off + 6, off + len);
    off += len;
  }
  return out;
}

int _u16(Uint8List b) => (b[0] << 8) | b[1];
int _u32(Uint8List b) => (b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3];
