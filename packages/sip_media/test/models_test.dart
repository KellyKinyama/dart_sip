import 'package:sip_media/sip_media.dart';
import 'package:test/test.dart';

void main() {
  group('OfferAnswerFlags.toJson', () {
    test('omits null fields', () {
      const f = OfferAnswerFlags(iceLite: true);
      expect(f.toJson(), {'iceLite': true});
    });

    test('serialises every supplied field', () {
      const f = OfferAnswerFlags(
        replaceOrigin: true,
        replaceSessionConnection: false,
        iceLite: true,
        rtcpMux: true,
        transportProtocol: 'UDP/TLS/RTP/SAVPF',
        addressFamily: 'IP4',
        label: 'caller',
      );
      expect(f.toJson(), {
        'replaceOrigin': true,
        'replaceSessionConnection': false,
        'iceLite': true,
        'rtcpMux': true,
        'transportProtocol': 'UDP/TLS/RTP/SAVPF',
        'addressFamily': 'IP4',
        'label': 'caller',
      });
    });
  });

  group('DeleteResult', () {
    test('empty deleted list is a noop', () {
      final r = DeleteResult.fromJson({'deleted': <String>[]});
      expect(r.wasNoop, isTrue);
    });

    test('missing deleted field is also a noop', () {
      final r = DeleteResult.fromJson(const <String, Object?>{});
      expect(r.wasNoop, isTrue);
    });

    test('non-empty deleted list is not a noop', () {
      final r = DeleteResult.fromJson({
        'deleted': ['call-1'],
      });
      expect(r.wasNoop, isFalse);
      expect(r.deleted, ['call-1']);
    });
  });

  group('LegStats.fromJson', () {
    test('parses minimal payload with defaults', () {
      final s = LegStats.fromJson(const {});
      expect(s.packetsIn, 0);
      expect(s.srtp, isFalse);
      expect(s.peerRelearnRejections, 0);
      expect(s.lastPacketAt, isNull);
    });

    test('parses full payload', () {
      final s = LegStats.fromJson({
        'packetsIn': 100,
        'packetsOut': 99,
        'packetsDropped': 1,
        'bytesIn': 16000,
        'bytesOut': 15800,
        'peerAddress': '192.0.2.10',
        'peerRtpPort': 40010,
        'peerRtcpPort': 40011,
        'lastPacketAt': '2024-01-01T00:00:01.000Z',
        'peerRelearnRejections': 2,
        'srtp': true,
        'dtls': true,
        'ice': true,
        // Unknown additive field — must be tolerated.
        'futureField': 'whatever',
      });
      expect(s.packetsIn, 100);
      expect(s.peerAddress, '192.0.2.10');
      expect(s.peerRtpPort, 40010);
      expect(s.lastPacketAt, isNotNull);
      expect(s.srtp, isTrue);
      expect(s.dtls, isTrue);
      expect(s.ice, isTrue);
      expect(s.peerRelearnRejections, 2);
    });
  });

  group('CallDetail.fromJson', () {
    test('parses callId and per-leg stats', () {
      final c = CallDetail.fromJson({
        'callId': 'abc',
        'legStats': {
          'from-tag-1': {'packetsIn': 5, 'srtp': true},
          'to-tag-2': {'packetsOut': 7},
        },
      });
      expect(c.callId, 'abc');
      expect(c.legStats.keys, unorderedEquals(['from-tag-1', 'to-tag-2']));
      expect(c.legStats['from-tag-1']!.packetsIn, 5);
      expect(c.legStats['from-tag-1']!.srtp, isTrue);
      expect(c.legStats['to-tag-2']!.packetsOut, 7);
    });
  });

  group('OfferRequest.toBodyJson', () {
    test('omits flags when null', () {
      const r = OfferRequest(callId: 'call-1', fromTag: 'ft', sdp: 'v=0');
      expect(r.toBodyJson(), {'fromTag': 'ft', 'sdp': 'v=0'});
    });

    test('embeds flags when present', () {
      const r = OfferRequest(
        callId: 'call-1',
        fromTag: 'ft',
        sdp: 'v=0',
        flags: OfferAnswerFlags(iceLite: true),
      );
      expect(r.toBodyJson(), {
        'fromTag': 'ft',
        'sdp': 'v=0',
        'flags': {'iceLite': true},
      });
    });
  });

  group('DtmfRequest.toJson', () {
    test('uses defaults when not supplied', () {
      const d = DtmfRequest(tag: 'ft', event: '5');
      expect(d.toJson(), {
        'tag': 'ft',
        'event': '5',
        'durationMs': 200,
        'volume': 10,
      });
    });
  });
}
