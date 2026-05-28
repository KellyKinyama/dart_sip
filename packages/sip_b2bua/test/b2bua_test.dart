import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _parser = SipParser();

final _aLocalEp = Endpoint(
  address: InternetAddress.loopbackIPv4,
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _aPeerEp = Endpoint(
  address: InternetAddress('192.0.2.10'),
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _bLocalEp = Endpoint(
  address: InternetAddress.loopbackIPv4,
  port: 5070,
  protocol: TransportProtocol.udp,
);
final _bPeerEp = Endpoint(
  address: InternetAddress('192.0.2.20'),
  port: 5060,
  protocol: TransportProtocol.udp,
);

final _aContact = NameAddr.parse('<sip:b2bua@127.0.0.1:5060;transport=udp>');
final _bContact = NameAddr.parse('<sip:b2bua@127.0.0.1:5070;transport=udp>');

class _FakeTransport implements SipTransport {
  _FakeTransport({required this.localEndpoint, required this.defaultPeer});

  final _incoming = StreamController<InboundSipMessage>.broadcast();
  final _events = StreamController<TransportEvent>.broadcast();
  final List<({Uint8List bytes, Endpoint dest})> sent = [];

  @override
  final Endpoint localEndpoint;
  final Endpoint defaultPeer;

  @override
  Stream<InboundSipMessage> get incoming => _incoming.stream;
  @override
  Stream<TransportEvent> get events => _events.stream;
  @override
  Future<void> start() async {}
  @override
  Future<void> close() async {
    await _incoming.close();
    await _events.close();
  }

  @override
  Future<void> send(List<int> bytes, Endpoint destination) async {
    sent.add((bytes: Uint8List.fromList(bytes), dest: destination));
  }

  void receive(String wireText, {Endpoint? from}) {
    final msg = _parser.parse(Uint8List.fromList(utf8.encode(wireText)));
    _incoming.add(InboundSipMessage(
      message: msg,
      source: from ?? defaultPeer,
      local: localEndpoint,
      receivedAt: DateTime.now(),
    ));
  }
}

Future<void> _pump([int n = 4]) async {
  for (var i = 0; i < n; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

String _aLegInvite({
  String branch = 'z9hG4bK-a-1',
  String callId = 'a-call-1',
  String body = '',
  String? contentType,
}) {
  final ct = contentType == null ? '' : 'Content-Type: $contentType\r\n';
  return 'INVITE sip:bob@b2bua.test SIP/2.0\r\n'
      'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=$branch\r\n'
      'Max-Forwards: 70\r\n'
      'From: "Alice" <sip:alice@atlanta.example>;tag=alice\r\n'
      'To: "Bob" <sip:bob@b2bua.test>\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: 1 INVITE\r\n'
      'Contact: <sip:alice@192.0.2.10:5060>\r\n'
      '${ct}Content-Length: ${utf8.encode(body).length}\r\n\r\n$body';
}

String _build200ForBLegInvite(
  SipRequest invite, {
  required String toTag,
  String body = '',
  String? contentType,
}) {
  final viaLines = StringBuffer();
  for (final h in invite.headersOf('via')) {
    viaLines.write('Via: ${h.value()}\r\n');
  }
  final to = invite.firstHeader('to')!.value();
  final from = invite.firstHeader('from')!.value();
  final callId = invite.callId!;
  final cseq = invite.firstHeader('cseq')!.value();
  final ct = contentType == null ? '' : 'Content-Type: $contentType\r\n';
  final bodyBytes = utf8.encode(body);
  return 'SIP/2.0 200 OK\r\n'
      '$viaLines'
      'From: $from\r\n'
      'To: $to;tag=$toTag\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: $cseq\r\n'
      'Contact: <sip:bob@192.0.2.20:5060>\r\n'
      '${ct}Content-Length: ${bodyBytes.length}\r\n\r\n$body';
}

String _buildNonFinalForBLegInvite(
  SipRequest invite, {
  required int code,
  required String reason,
  String toTag = 'btag',
}) {
  final viaLines = StringBuffer();
  for (final h in invite.headersOf('via')) {
    viaLines.write('Via: ${h.value()}\r\n');
  }
  final to = invite.firstHeader('to')!.value();
  final from = invite.firstHeader('from')!.value();
  final callId = invite.callId!;
  final cseq = invite.firstHeader('cseq')!.value();
  return 'SIP/2.0 $code $reason\r\n'
      '$viaLines'
      'From: $from\r\n'
      'To: $to;tag=$toTag\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: $cseq\r\n'
      'Content-Length: 0\r\n\r\n';
}

void main() {
  group('B2bua', () {
    late _FakeTransport aT;
    late _FakeTransport bT;
    late B2bua b2bua;

    setUp(() {
      aT = _FakeTransport(localEndpoint: _aLocalEp, defaultPeer: _aPeerEp);
      bT = _FakeTransport(localEndpoint: _bLocalEp, defaultPeer: _bPeerEp);
    });

    tearDown(() async {
      await b2bua.stop();
      await aT.close();
      await bT.close();
    });

    test('bridges A-leg INVITE to B-leg, mirrors 200 OK with SDP body',
        () async {
      b2bua = B2bua(
        aTransport: aT,
        bTransport: bT,
        aLocalContact: _aContact,
        bLocalContact: _bContact,
        routeInvite: (_) async => B2buaRoute(
          destination: _bPeerEp,
          requestUri: SipUri.parse('sip:bob@192.0.2.20:5060'),
          to: NameAddr.parse('<sip:bob@192.0.2.20:5060>'),
        ),
      );
      await b2bua.start();

      const sdp = 'v=0\r\no=alice 1 1 IN IP4 192.0.2.10\r\n';
      aT.receive(_aLegInvite(body: sdp, contentType: 'application/sdp'));
      await _pump();

      // A-leg saw the 100 Trying.
      final aSent = aT.sent.map((m) => _parser.parse(m.bytes)).toList();
      expect(
        aSent.whereType<SipResponse>().any((r) => r.statusCode == 100),
        isTrue,
        reason: 'A-leg should receive 100 Trying',
      );

      // B-leg saw a fresh INVITE.
      expect(bT.sent, hasLength(1), reason: 'B-leg INVITE');
      final bInvite = _parser.parse(bT.sent.single.bytes) as SipRequest;
      expect(bInvite.method, 'INVITE');
      expect(bInvite.requestUri, 'sip:bob@192.0.2.20:5060');
      // Body and Content-Type mirrored.
      expect(utf8.decode(bInvite.bodyBytes()), sdp);
      expect(
        bInvite.firstHeader('content-type')!.value().trim(),
        'application/sdp',
      );
      // Call-ID is fresh (B2BUA mints a new one).
      expect(bInvite.callId, isNot('a-call-1'));

      // Simulate the callee answering with 200 OK + SDP.
      const answerSdp = 'v=0\r\no=bob 2 2 IN IP4 192.0.2.20\r\n';
      bT.receive(_build200ForBLegInvite(
        bInvite,
        toTag: 'bob-tag',
        body: answerSdp,
        contentType: 'application/sdp',
      ));
      await _pump();

      // B-leg sent an end-to-end ACK for the 2xx.
      final bRequests = bT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .toList();
      expect(
        bRequests.where((r) => r.method == 'ACK'),
        isNotEmpty,
        reason: 'B-leg should send end-to-end ACK',
      );

      // A-leg saw 200 OK with the callee's SDP.
      final aFinal = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.statusCode == 200);
      expect(utf8.decode(aFinal.bodyBytes()), answerSdp);
      expect(
        aFinal.firstHeader('content-type')!.value().trim(),
        'application/sdp',
      );
    });

    test('mirrors B-leg non-2xx final (486 Busy) onto the A-leg', () async {
      b2bua = B2bua(
        aTransport: aT,
        bTransport: bT,
        aLocalContact: _aContact,
        bLocalContact: _bContact,
        routeInvite: (_) async => B2buaRoute(
          destination: _bPeerEp,
          requestUri: SipUri.parse('sip:bob@192.0.2.20:5060'),
          to: NameAddr.parse('<sip:bob@192.0.2.20:5060>'),
        ),
      );
      await b2bua.start();

      aT.receive(_aLegInvite());
      await _pump();

      final bInvite = _parser.parse(bT.sent.single.bytes) as SipRequest;
      bT.receive(_buildNonFinalForBLegInvite(
        bInvite,
        code: 486,
        reason: 'Busy Here',
      ));
      await _pump();

      final aFinals = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .where((r) => r.statusCode >= 200)
          .toList();
      expect(aFinals, hasLength(1));
      expect(aFinals.single.statusCode, 486);
      expect(aFinals.single.reasonPhrase, 'Busy Here');
    });

    test('returns 404 when routeInvite yields null', () async {
      b2bua = B2bua(
        aTransport: aT,
        bTransport: bT,
        aLocalContact: _aContact,
        bLocalContact: _bContact,
        routeInvite: (_) async => null,
      );
      await b2bua.start();

      aT.receive(_aLegInvite());
      await _pump();

      // B-leg never saw an INVITE.
      expect(bT.sent, isEmpty);

      final aFinals = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .where((r) => r.statusCode >= 200)
          .toList();
      expect(aFinals, hasLength(1));
      expect(aFinals.single.statusCode, 404);
    });
  });
}
