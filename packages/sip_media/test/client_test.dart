import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_media/sip_media.dart';
import 'package:test/test.dart';

void main() {
  group('RtpengineClient', () {
    test('ping returns engine body verbatim', () async {
      final transport = FakeRtpengineTransport((req) {
        expect(req.method, 'GET');
        expect(req.path, '/ping');
        return RtpengineResponse(
          statusCode: 200,
          bodyBytes: Uint8List.fromList(utf8.encode('pong')),
        );
      });
      final client = RtpengineClient(transport: transport);
      expect(await client.ping(), 'pong');
    });

    test('listCalls decodes the calls array', () async {
      final transport = FakeRtpengineTransport(
        (req) => jsonResponse({
          'calls': ['call-a', 'call-b'],
        }),
      );
      final client = RtpengineClient(transport: transport);
      expect(await client.listCalls(), ['call-a', 'call-b']);
    });

    test('offer URL-encodes the call id and posts the body', () async {
      RtpengineRequest? captured;
      final transport = FakeRtpengineTransport((req) {
        captured = req;
        return jsonResponse({'sdp': 'v=0\r\nrewritten'});
      });
      final client = RtpengineClient(transport: transport);
      final resp = await client.offer(
        const OfferRequest(
          callId: 'call/with/slashes',
          fromTag: 'ft',
          sdp: 'v=0',
          flags: OfferAnswerFlags(iceLite: true),
        ),
      );
      expect(resp.sdp, 'v=0\r\nrewritten');
      expect(captured!.method, 'POST');
      expect(captured!.path, '/calls/call%2Fwith%2Fslashes/offer');
      expect(captured!.body, {
        'fromTag': 'ft',
        'sdp': 'v=0',
        'flags': {'iceLite': true},
      });
    });

    test('answer hits the /answer subpath', () async {
      RtpengineRequest? captured;
      final transport = FakeRtpengineTransport((req) {
        captured = req;
        return jsonResponse({'sdp': 'v=0'});
      });
      final client = RtpengineClient(transport: transport);
      await client.answer(
        const AnswerRequest(
          callId: 'c1',
          fromTag: 'ft',
          toTag: 'tt',
          sdp: 'v=0',
        ),
      );
      expect(captured!.path, '/calls/c1/answer');
      expect(captured!.body, {'fromTag': 'ft', 'toTag': 'tt', 'sdp': 'v=0'});
    });

    test('deleteCall with no tag sends body-less DELETE', () async {
      RtpengineRequest? captured;
      final transport = FakeRtpengineTransport((req) {
        captured = req;
        return jsonResponse({
          'deleted': ['c1'],
        });
      });
      final client = RtpengineClient(transport: transport);
      final r = await client.deleteCall('c1');
      expect(captured!.method, 'DELETE');
      expect(captured!.body, isNull);
      expect(r.deleted, ['c1']);
      expect(r.wasNoop, isFalse);
    });

    test('deleteCall with tag attaches body', () async {
      RtpengineRequest? captured;
      final transport = FakeRtpengineTransport((req) {
        captured = req;
        return jsonResponse({'deleted': <String>[]});
      });
      final client = RtpengineClient(transport: transport);
      final r = await client.deleteCall('c1', fromTag: 'ft');
      expect(captured!.body, {'fromTag': 'ft'});
      expect(r.wasNoop, isTrue);
    });

    test('blockDtmf hits leg subpath', () async {
      RtpengineRequest? captured;
      final transport = FakeRtpengineTransport((req) {
        captured = req;
        return jsonResponse({'ok': true});
      });
      final client = RtpengineClient(transport: transport);
      await client.blockDtmf(callId: 'c1', tag: 'ft');
      expect(captured!.path, '/calls/c1/legs/ft/block/dtmf');
    });

    test('unblockMedia hits leg subpath', () async {
      RtpengineRequest? captured;
      final transport = FakeRtpengineTransport((req) {
        captured = req;
        return jsonResponse({'ok': true});
      });
      final client = RtpengineClient(transport: transport);
      await client.unblockMedia(callId: 'c1', tag: 'ft');
      expect(captured!.path, '/calls/c1/legs/ft/unblock/media');
    });

    test('startRecording hits recording subpath', () async {
      RtpengineRequest? captured;
      final transport = FakeRtpengineTransport((req) {
        captured = req;
        return jsonResponse({'ok': true});
      });
      final client = RtpengineClient(transport: transport);
      await client.startRecording('c1');
      expect(captured!.path, '/calls/c1/recording/start');
    });

    test('injectDtmf posts DtmfRequest body', () async {
      RtpengineRequest? captured;
      final transport = FakeRtpengineTransport((req) {
        captured = req;
        return jsonResponse({'ok': true});
      });
      final client = RtpengineClient(transport: transport);
      await client.injectDtmf(
        'c1',
        const DtmfRequest(tag: 'ft', event: '7', durationMs: 100, volume: 8),
      );
      expect(captured!.path, '/calls/c1/dtmf');
      expect(captured!.body, {
        'tag': 'ft',
        'event': '7',
        'durationMs': 100,
        'volume': 8,
      });
    });

    test('non-2xx with JSON error envelope throws RtpengineException', () {
      final transport = FakeRtpengineTransport(
        (req) => errorResponse(409, 'leg already exists'),
      );
      final client = RtpengineClient(transport: transport);
      expect(
        () => client.offer(
          const OfferRequest(callId: 'c1', fromTag: 'ft', sdp: 'v=0'),
        ),
        throwsA(
          isA<RtpengineException>()
              .having((e) => e.statusCode, 'statusCode', 409)
              .having((e) => e.message, 'message', 'leg already exists'),
        ),
      );
    });

    test('non-2xx with non-JSON body falls back to raw body', () {
      final transport = FakeRtpengineTransport(
        (req) => RtpengineResponse(
          statusCode: 500,
          bodyBytes: Uint8List.fromList(utf8.encode('internal boom')),
        ),
      );
      final client = RtpengineClient(transport: transport);
      expect(
        () => client.ping(),
        throwsA(
          isA<RtpengineException>()
              .having((e) => e.statusCode, 'statusCode', 500)
              .having((e) => e.message, 'message', 'internal boom'),
        ),
      );
    });

    test('records every request in order', () async {
      final transport = FakeRtpengineTransport(
        (req) => jsonResponse({'sdp': 'v=0'}),
      );
      final client = RtpengineClient(transport: transport);
      await client.offer(
        const OfferRequest(callId: 'c1', fromTag: 'ft', sdp: 'v=0'),
      );
      await client.answer(
        const AnswerRequest(
          callId: 'c1',
          fromTag: 'ft',
          toTag: 'tt',
          sdp: 'v=0',
        ),
      );
      expect(transport.requests.map((r) => r.path), [
        '/calls/c1/offer',
        '/calls/c1/answer',
      ]);
    });
  });
}
