import 'package:sip_media/sip_media.dart';
import 'package:test/test.dart';

void main() {
  group('FakeRtpengine', () {
    late FakeRtpengine engine;
    late RtpengineClient client;

    setUp(() {
      engine = FakeRtpengine();
      client = RtpengineClient(
        transport: FakeRtpengineTransport(engine.handle),
      );
    });

    test('ping returns pong', () async {
      expect(await client.ping(), 'pong');
    });

    test('offer/answer creates a call with two legs', () async {
      await client.offer(
        const OfferRequest(
          callId: 'c1',
          fromTag: 'caller',
          sdp: 'v=0\r\noffer',
        ),
      );
      await client.answer(
        const AnswerRequest(
          callId: 'c1',
          fromTag: 'caller',
          toTag: 'callee',
          sdp: 'v=0\r\nanswer',
        ),
      );

      final detail = await client.getCall('c1');
      expect(detail.callId, 'c1');
      expect(detail.legStats.keys, unorderedEquals(['caller', 'callee']));
    });

    test('re-offer with same fromTag is idempotent', () async {
      final first = await client.offer(
        const OfferRequest(
          callId: 'c1',
          fromTag: 'caller',
          sdp: 'v=0\r\nfirst',
        ),
      );
      final second = await client.offer(
        const OfferRequest(
          callId: 'c1',
          fromTag: 'caller',
          sdp: 'v=0\r\nsecond',
        ),
      );
      expect(first.sdp, second.sdp);
      expect(engine.callCount, 1);
    });

    test('DELETE is idempotent: second call returns wasNoop', () async {
      await client.offer(
        const OfferRequest(callId: 'c1', fromTag: 'caller', sdp: 'v=0'),
      );
      final first = await client.deleteCall('c1');
      expect(first.wasNoop, isFalse);
      final second = await client.deleteCall('c1');
      expect(second.wasNoop, isTrue);
    });

    test('getCall on unknown call throws 404', () {
      expect(
        () => client.getCall('nope'),
        throwsA(
          isA<RtpengineException>().having(
            (e) => e.statusCode,
            'statusCode',
            404,
          ),
        ),
      );
    });

    test('listCalls reflects current set', () async {
      expect(await client.listCalls(), isEmpty);
      await client.offer(
        const OfferRequest(callId: 'c1', fromTag: 'ft', sdp: 'v=0'),
      );
      await client.offer(
        const OfferRequest(callId: 'c2', fromTag: 'ft', sdp: 'v=0'),
      );
      expect(await client.listCalls(), unorderedEquals(['c1', 'c2']));
    });

    test('per-leg block requires existing leg', () async {
      await client.offer(
        const OfferRequest(callId: 'c1', fromTag: 'caller', sdp: 'v=0'),
      );
      // Existing leg is fine.
      await client.blockDtmf(callId: 'c1', tag: 'caller');
      // Unknown leg yields 404.
      expect(
        () => client.blockDtmf(callId: 'c1', tag: 'ghost'),
        throwsA(
          isA<RtpengineException>().having(
            (e) => e.statusCode,
            'statusCode',
            404,
          ),
        ),
      );
    });
  });
}
