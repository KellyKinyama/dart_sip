import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_media/sip_media.dart';
import 'package:test/test.dart';

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));

const _sampleSdp =
    'v=0\r\n'
    'o=- 1 1 IN IP4 10.0.0.5\r\n'
    's=-\r\n'
    'c=IN IP4 10.0.0.5\r\n'
    't=0 0\r\n'
    'm=audio 7000 RTP/AVP 0\r\n';

void main() {
  late FakeRtpengine engine;
  late RtpengineClient client;
  late MediaAnchor anchor;
  late FakeRtpengineTransport transport;

  setUp(() {
    engine = FakeRtpengine();
    transport = FakeRtpengineTransport(engine.handle);
    client = RtpengineClient(transport: transport);
    anchor = MediaAnchor(client: client);
  });

  test('anchorOffer round-trips SDP through the engine', () async {
    final out = await anchor.anchorOffer(
      callId: 'call-1',
      fromTag: 'A',
      sdp: _b(_sampleSdp),
    );
    expect(utf8.decode(out), _sampleSdp);
    final off = transport.requests.single;
    expect(off.method, 'POST');
    expect(off.path, '/calls/call-1/offer');
    final body = off.body!;
    expect(body['fromTag'], 'A');
    final flags = body['flags']! as Map<String, Object?>;
    expect(flags['iceLite'], true);
    expect(flags['rtcpMux'], true);
    expect(flags['transportProtocol'], 'UDP/TLS/RTP/SAVPF');
  });

  test('anchorAnswer posts /answer with toTag', () async {
    await anchor.anchorOffer(
      callId: 'call-2',
      fromTag: 'A',
      sdp: _b(_sampleSdp),
    );
    await anchor.anchorAnswer(
      callId: 'call-2',
      fromTag: 'A',
      toTag: 'B',
      sdp: _b(_sampleSdp),
    );
    expect(transport.requests.length, 2);
    expect(transport.requests[1].path, '/calls/call-2/answer');
    expect(transport.requests[1].body!['toTag'], 'B');
  });

  test('tearDown DELETEs the call; second call is a no-op', () async {
    await anchor.anchorOffer(
      callId: 'call-3',
      fromTag: 'A',
      sdp: _b(_sampleSdp),
    );
    final r1 = await anchor.tearDown('call-3');
    expect(r1.deleted, ['call-3']);
    final r2 = await anchor.tearDown('call-3');
    expect(r2.deleted, isEmpty);
  });

  test('asBodyRewriter passes non-SDP through unchanged', () async {
    final r = anchor.asBodyRewriter(fromTagFor: (_, __) => 'A');
    final out = await r(
      _b('hello world'),
      'text/plain',
      'call-4',
      BodyPhase.aOfferToB,
    );
    expect(utf8.decode(out), 'hello world');
    expect(transport.requests, isEmpty);
  });

  test('asBodyRewriter routes aOfferToB to offer', () async {
    final r = anchor.asBodyRewriter(fromTagFor: (_, __) => 'A');
    await r(_b(_sampleSdp), 'application/sdp', 'call-5', BodyPhase.aOfferToB);
    expect(transport.requests.single.path, '/calls/call-5/offer');
  });

  test('asBodyRewriter routes bAnswerToA to answer when toTag known', () async {
    final r = anchor.asBodyRewriter(
      fromTagFor: (_, __) => 'A',
      toTagFor: (_, __) => 'B',
    );
    // Seed an offer leg first so /answer is accepted.
    await anchor.anchorOffer(
      callId: 'call-6',
      fromTag: 'A',
      sdp: _b(_sampleSdp),
    );
    await r(_b(_sampleSdp), 'application/sdp', 'call-6', BodyPhase.bAnswerToA);
    expect(transport.requests.last.path, '/calls/call-6/answer');
  });

  test('asBodyRewriter falls back to offer when toTag is null', () async {
    final r = anchor.asBodyRewriter(
      fromTagFor: (_, __) => 'A',
      // no toTagFor
    );
    await r(_b(_sampleSdp), 'application/sdp', 'call-7', BodyPhase.bAnswerToA);
    expect(transport.requests.single.path, '/calls/call-7/offer');
  });

  test('custom flags override the WebRTC defaults', () async {
    await anchor.anchorOffer(
      callId: 'call-8',
      fromTag: 'A',
      sdp: _b(_sampleSdp),
      flags: const OfferAnswerFlags(
        iceLite: false,
        transportProtocol: 'RTP/AVP',
      ),
    );
    final flags =
        transport.requests.single.body!['flags']! as Map<String, Object?>;
    expect(flags['iceLite'], false);
    expect(flags['transportProtocol'], 'RTP/AVP');
    expect(flags.containsKey('rtcpMux'), isFalse);
  });
}
