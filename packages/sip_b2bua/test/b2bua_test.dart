import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_testnet/sip_testnet.dart';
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
    _incoming.add(
      InboundSipMessage(
        message: msg,
        source: from ?? defaultPeer,
        local: localEndpoint,
        receivedAt: DateTime.now(),
      ),
    );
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
  String contact = '<sip:bob@192.0.2.20:5060>',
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
      'Contact: $contact\r\n'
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

/// Build a 200 OK for an arbitrary B-leg request (BYE / CANCEL).
String _build200ForBLegRequest(
  SipRequest req, {
  String? toTag,
  int status = 200,
  String reason = 'OK',
}) {
  final viaLines = StringBuffer();
  for (final h in req.headersOf('via')) {
    viaLines.write('Via: ${h.value()}\r\n');
  }
  final to = req.firstHeader('to')!.value();
  final from = req.firstHeader('from')!.value();
  final callId = req.callId!;
  final cseq = req.firstHeader('cseq')!.value();
  final toLine = toTag == null ? to : '$to;tag=$toTag';
  return 'SIP/2.0 $status $reason\r\n'
      '$viaLines'
      'From: $from\r\n'
      'To: $toLine\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: $cseq\r\n'
      'Content-Length: 0\r\n\r\n';
}

String _aLegByeFor200(
  SipResponse aLeg200, {
  String branch = 'z9hG4bK-a-bye-1',
  int cseq = 2,
}) {
  // BYE flows in the same direction as the INVITE (caller→B2BUA).
  // From = original A-side From (caller), with caller's tag.
  // To = the A-side 200 OK's To (with the B2BUA's minted tag).
  final from = aLeg200.firstHeader('from')!.value();
  final to = aLeg200.firstHeader('to')!.value();
  final callId = aLeg200.callId!;
  final contact = aLeg200.firstHeader('contact')!.value();
  // Request-URI is the remote target (the B2BUA's A-leg contact).
  final uri = contact.replaceAll(RegExp(r'^<|>$'), '');
  return 'BYE $uri SIP/2.0\r\n'
      'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=$branch\r\n'
      'Max-Forwards: 70\r\n'
      'From: $from\r\n'
      'To: $to\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: $cseq BYE\r\n'
      'Content-Length: 0\r\n\r\n';
}

String _aLegInDialogFor200(
  String method,
  SipResponse aLeg200, {
  required String branch,
  required int cseq,
  String body = '',
  String? contentType,
  List<MapEntry<String, String>> extraHeaders = const [],
}) {
  final from = aLeg200.firstHeader('from')!.value();
  final to = aLeg200.firstHeader('to')!.value();
  final callId = aLeg200.callId!;
  final contact = aLeg200.firstHeader('contact')!.value();
  final uri = contact.replaceAll(RegExp(r'^<|>$'), '');
  final ct = contentType == null ? '' : 'Content-Type: $contentType\r\n';
  final extra = StringBuffer();
  for (final h in extraHeaders) {
    extra.write('${h.key}: ${h.value}\r\n');
  }
  final bodyBytes = utf8.encode(body);
  return '$method $uri SIP/2.0\r\n'
      'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=$branch\r\n'
      'Max-Forwards: 70\r\n'
      'From: $from\r\n'
      'To: $to\r\n'
      'Call-ID: $callId\r\n'
      'Contact: <sip:alice@192.0.2.10:5060>\r\n'
      'CSeq: $cseq $method\r\n'
      '$extra'
      '${ct}Content-Length: ${bodyBytes.length}\r\n\r\n$body';
}

/// CANCEL the original INVITE (same Call-ID / From-tag / To-no-tag /
/// CSeq number; CSeq method is CANCEL; same top-Via branch).
String _aLegCancelFor(SipRequest invite) {
  final via = invite.firstHeader('via')!.value();
  final from = invite.firstHeader('from')!.value();
  final to = invite.firstHeader('to')!.value();
  final callId = invite.callId!;
  final cseqNum = invite.parseCSeq().sequence;
  return 'CANCEL ${invite.requestUri} SIP/2.0\r\n'
      'Via: $via\r\n'
      'Max-Forwards: 70\r\n'
      'From: $from\r\n'
      'To: $to\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: $cseqNum CANCEL\r\n'
      'Content-Length: 0\r\n\r\n';
}

/// Build a callee-initiated BYE on the B-leg dialog established by
/// [bInvite] and its 200 OK (the 200 OK is rebuilt locally from
/// [calleeTag] — same as what `_build200ForBLegInvite` returned).
String _bLegByeFromCallee(
  SipRequest bInvite, {
  required String calleeTag,
  String branch = 'z9hG4bK-b-bye-1',
  int cseq = 1,
}) {
  // From callee's POV the dialog is inverted: From=callee, To=us.
  final origFrom = bInvite.firstHeader('from')!.value();
  final origTo = bInvite.firstHeader('to')!.value();
  final origContact = bInvite.firstHeader('contact')!.value();
  final callId = bInvite.callId!;
  final uri = origContact.replaceAll(RegExp(r'^<|>$'), '');
  return 'BYE $uri SIP/2.0\r\n'
      'Via: SIP/2.0/UDP 192.0.2.20:5060;branch=$branch\r\n'
      'Max-Forwards: 70\r\n'
      'From: $origTo;tag=$calleeTag\r\n'
      'To: $origFrom\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: $cseq BYE\r\n'
      'Content-Length: 0\r\n\r\n';
}

/// Build a callee-initiated in-dialog request on the B-leg dialog.
/// Mirror of [_aLegInDialogFor200] for the B side: the From/To are
/// swapped relative to the original B-leg INVITE so the request
/// appears to come from the callee.
String _bLegInDialogFromCallee(
  String method,
  SipRequest bInvite, {
  required String calleeTag,
  required String branch,
  required int cseq,
  String body = '',
  String? contentType,
  List<MapEntry<String, String>> extraHeaders = const [],
}) {
  final origFrom = bInvite.firstHeader('from')!.value();
  final origTo = bInvite.firstHeader('to')!.value();
  final origContact = bInvite.firstHeader('contact')!.value();
  final callId = bInvite.callId!;
  final uri = origContact.replaceAll(RegExp(r'^<|>$'), '');
  final ct = contentType == null ? '' : 'Content-Type: $contentType\r\n';
  final extra = StringBuffer();
  for (final h in extraHeaders) {
    extra.write('${h.key}: ${h.value}\r\n');
  }
  final bodyBytes = utf8.encode(body);
  return '$method $uri SIP/2.0\r\n'
      'Via: SIP/2.0/UDP 192.0.2.20:5060;branch=$branch\r\n'
      'Max-Forwards: 70\r\n'
      'From: $origTo;tag=$calleeTag\r\n'
      'To: $origFrom\r\n'
      'Call-ID: $callId\r\n'
      'Contact: <sip:bob@192.0.2.20:5060>\r\n'
      'CSeq: $cseq $method\r\n'
      '$extra'
      '${ct}Content-Length: ${bodyBytes.length}\r\n\r\n$body';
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

    test(
      'bridges A-leg INVITE to B-leg, mirrors 200 OK with SDP body',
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
        bT.receive(
          _build200ForBLegInvite(
            bInvite,
            toTag: 'bob-tag',
            body: answerSdp,
            contentType: 'application/sdp',
          ),
        );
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
      },
    );

    test(
      'invokes bodyRewriter for A-offer and B-answer SDP and forwards rewritten bodies',
      () async {
        final calls = <(B2buaBodyPhase, String, String)>[];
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
          bodyRewriter: (body, ct, callId, phase) async {
            calls.add((phase, ct, utf8.decode(body)));
            // Append a marker so we can prove the rewritten body is
            // the one that gets forwarded.
            return Uint8List.fromList(
              utf8.encode('${utf8.decode(body)};rewritten=$phase'),
            );
          },
        );
        await b2bua.start();

        const sdp = 'v=0\r\no=alice 1 1 IN IP4 192.0.2.10\r\n';
        aT.receive(_aLegInvite(body: sdp, contentType: 'application/sdp'));
        await _pump();

        // Verify the B-leg INVITE carried the rewritten body.
        final bInvite = bT.sent
            .map((m) => _parser.parse(m.bytes))
            .whereType<SipRequest>()
            .firstWhere((r) => r.method == 'INVITE');
        expect(
          utf8.decode(bInvite.bodyBytes()),
          contains('rewritten=B2buaBodyPhase.aOfferToB'),
        );

        // Now the callee answers.
        const answerSdp = 'v=0\r\no=bob 2 2 IN IP4 192.0.2.20\r\n';
        bT.receive(
          _build200ForBLegInvite(
            bInvite,
            toTag: 'bob-tag',
            body: answerSdp,
            contentType: 'application/sdp',
          ),
        );
        await _pump();

        final aFinal = aT.sent
            .map((m) => _parser.parse(m.bytes))
            .whereType<SipResponse>()
            .firstWhere((r) => r.statusCode == 200);
        expect(
          utf8.decode(aFinal.bodyBytes()),
          contains('rewritten=B2buaBodyPhase.bAnswerToA'),
        );

        // Hook was invoked exactly twice with the expected phases.
        expect(calls.map((e) => e.$1), [
          B2buaBodyPhase.aOfferToB,
          B2buaBodyPhase.bAnswerToA,
        ]);
        expect(calls.every((e) => e.$2 == 'application/sdp'), isTrue);
      },
    );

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
      bT.receive(
        _buildNonFinalForBLegInvite(bInvite, code: 486, reason: 'Busy Here'),
      );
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

    test('bridges A-leg BYE to B-leg on an established call', () async {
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

      // 1. Establish the call.
      aT.receive(_aLegInvite());
      await _pump();
      final bInvite = _parser.parse(bT.sent.single.bytes) as SipRequest;
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();

      final aLeg200 = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.statusCode == 200);

      // Snapshot what each transport has sent so far; the BYE/200 will
      // append to these.
      final bSentBefore = bT.sent.length;
      final aSentBefore = aT.sent.length;

      // 2. Caller sends BYE on the established dialog.
      aT.receive(_aLegByeFor200(aLeg200));
      await _pump();

      // 3. B-leg saw a BYE forwarded by the B2BUA.
      final bNew = bT.sent
          .skip(bSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .toList();
      expect(bNew.where((r) => r.method == 'BYE'), hasLength(1));
      final bBye = bNew.firstWhere((r) => r.method == 'BYE');
      // BYE rides the B-leg dialog: Call-ID matches the B-leg INVITE.
      expect(bBye.callId, bInvite.callId);

      // 4. Callee answers the BYE.
      bT.receive(_build200ForBLegRequest(bBye));
      await _pump();

      // 5. A-leg saw 200 OK for the BYE.
      final aNew = aT.sent
          .skip(aSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .toList();
      expect(
        aNew.where((r) => r.statusCode == 200),
        isNotEmpty,
        reason: 'A-leg should see 200 OK to BYE',
      );
    });

    test('hangup sends BYE on both legs of an answered call', () async {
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
      final events = <B2buaCallEvent>[];
      b2bua.callEvents.listen(events.add);
      await b2bua.start();

      aT.receive(_aLegInvite());
      await _pump();
      final aCallId =
          (_parser.parse(Uint8List.fromList(utf8.encode(_aLegInvite())))
                  as SipRequest)
              .callId!;
      expect(await b2bua.hangup(aCallId), isFalse, reason: 'not answered');
      final bInvite = _parser.parse(bT.sent.single.bytes) as SipRequest;
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();
      expect(b2bua.activeCallIds, [aCallId]);
      final aSentBefore = aT.sent.length;
      final bSentBefore = bT.sent.length;

      final done = b2bua.hangup(aCallId);
      await _pump();
      final byes = [
        for (final (t, before) in [(aT, aSentBefore), (bT, bSentBefore)])
          t.sent
              .skip(before)
              .map((m) => _parser.parse(m.bytes))
              .whereType<SipRequest>()
              .singleWhere((r) => r.method == 'BYE'),
      ];
      aT.receive(_build200ForBLegRequest(byes[0]));
      bT.receive(_build200ForBLegRequest(byes[1]));

      expect(await done, isTrue);
      expect(byes[1].callId, bInvite.callId);
      expect(b2bua.activeCallIds, isEmpty);
      expect(
        events.whereType<B2buaCallEnded>().single.reason,
        B2buaEndReason.terminated,
      );
      expect(await b2bua.hangup(aCallId), isFalse, reason: 'already ended');
    });

    test(
      'bridges A-leg CANCEL to B-leg before the INVITE is answered',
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

        // 1. Caller INVITEs. B-leg INVITE goes out, but callee does not
        //    answer yet.
        final aInviteWire = _aLegInvite();
        aT.receive(aInviteWire);
        await _pump();
        final aInvite =
            _parser.parse(Uint8List.fromList(utf8.encode(aInviteWire)))
                as SipRequest;
        final bInvite = _parser.parse(bT.sent.single.bytes) as SipRequest;
        expect(bInvite.method, 'INVITE');

        // 2. Caller CANCELs before the callee answers.
        aT.receive(_aLegCancelFor(aInvite));
        await _pump();

        // 3. B-leg saw a CANCEL with the same Call-ID as the B-leg
        //    INVITE.
        final bRequests = bT.sent
            .map((m) => _parser.parse(m.bytes))
            .whereType<SipRequest>()
            .toList();
        final bCancels = bRequests.where((r) => r.method == 'CANCEL').toList();
        expect(bCancels, hasLength(1));
        expect(bCancels.single.callId, bInvite.callId);

        // 4. Callee answers the CANCEL (200 OK) and 487s the INVITE.
        bT.receive(_build200ForBLegRequest(bCancels.single));
        bT.receive(
          _buildNonFinalForBLegInvite(
            bInvite,
            code: 487,
            reason: 'Request Terminated',
          ),
        );
        await _pump();

        // 5. A-leg saw a 200 OK to its CANCEL and a 487 to its INVITE.
        final aResponses = aT.sent
            .map((m) => _parser.parse(m.bytes))
            .whereType<SipResponse>()
            .toList();
        // 200 to CANCEL: matches the CSeq method = CANCEL.
        expect(
          aResponses.where(
            (r) => r.statusCode == 200 && r.parseCSeq().method == 'CANCEL',
          ),
          hasLength(1),
          reason: 'A-leg should see 200 OK to CANCEL',
        );
        // 487 to INVITE: CSeq method = INVITE.
        expect(
          aResponses.where(
            (r) => r.statusCode == 487 && r.parseCSeq().method == 'INVITE',
          ),
          hasLength(1),
          reason: 'A-leg INVITE should be answered 487 Request Terminated',
        );
      },
    );

    test('bridges B-leg BYE to A-leg when callee hangs up first', () async {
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

      // 1. Establish the call.
      aT.receive(_aLegInvite());
      await _pump();
      final bInvite = _parser.parse(bT.sent.single.bytes) as SipRequest;
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();

      // Snapshot what each transport has sent so far.
      final bSentBefore = bT.sent.length;
      final aSentBefore = aT.sent.length;

      // 2. Callee hangs up: BYE arrives on the B-leg dialog.
      bT.receive(_bLegByeFromCallee(bInvite, calleeTag: 'bob-tag'));
      await _pump();

      // 3. A-leg saw a BYE forwarded by the B2BUA toward the caller.
      final aNew = aT.sent
          .skip(aSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .toList();
      final aBye = aNew.whereType<SipRequest>().firstWhere(
        (r) => r.method == 'BYE',
      );
      // Rides the A-leg dialog: same Call-ID as the original A-leg
      // INVITE.
      expect(aBye.callId, 'a-call-1');

      // 4. Caller answers the BYE.
      aT.receive(_build200ForBLegRequest(aBye));
      await _pump();

      // 5. B-leg saw 200 OK for the callee's original BYE.
      final bNew = bT.sent
          .skip(bSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .toList();
      expect(
        bNew.where((r) => r.statusCode == 200 && r.parseCSeq().method == 'BYE'),
        isNotEmpty,
        reason: 'B-leg should see 200 OK to its BYE',
      );
    });

    test('bridges A-leg re-INVITE (hold) to B-leg with ACK', () async {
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
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();
      final aLeg200 = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.statusCode == 200);

      final bSentBefore = bT.sent.length;
      final aSentBefore = aT.sent.length;

      const holdSdp = 'v=0\r\no=alice 3 3 IN IP4 192.0.2.10\r\na=sendonly\r\n';
      aT.receive(
        _aLegInDialogFor200(
          'INVITE',
          aLeg200,
          branch: 'z9hG4bK-a-reinv-1',
          cseq: 2,
          body: holdSdp,
          contentType: 'application/sdp',
        ),
      );
      await _pump();

      final bNewReqs = bT.sent
          .skip(bSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .toList();
      final bReInvite = bNewReqs.firstWhere((r) => r.method == 'INVITE');
      expect(
        bReInvite.callId,
        bInvite.callId,
        reason: 'rides the established B-leg dialog',
      );
      expect(utf8.decode(bReInvite.bodyBytes()), holdSdp);

      const heldAnswer = 'v=0\r\no=bob 4 4 IN IP4 192.0.2.20\r\na=recvonly\r\n';
      bT.receive(
        _build200ForBLegInvite(
          bReInvite,
          toTag: 'bob-tag',
          body: heldAnswer,
          contentType: 'application/sdp',
        ),
      );
      await _pump();

      final bAfter = bT.sent
          .skip(bSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .toList();
      expect(
        bAfter.where((r) => r.method == 'ACK'),
        isNotEmpty,
        reason: 'B-leg re-INVITE 2xx needs end-to-end ACK',
      );

      final aReInvite200 = aT.sent
          .skip(aSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere(
            (r) => r.statusCode == 200 && r.parseCSeq().method == 'INVITE',
          );
      expect(utf8.decode(aReInvite200.bodyBytes()), heldAnswer);
    });

    test(
      'rewrites a re-INVITE answer with the phase of the leg that sent it',
      () async {
        final phases = <(B2buaBodyPhase, String)>[];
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
          bodyRewriter: (body, ct, callId, phase) async {
            phases.add((phase, utf8.decode(body).split('\r\n')[1]));
            return body;
          },
        );
        await b2bua.start();

        aT.receive(_aLegInvite());
        await _pump();
        final bInvite = _parser.parse(bT.sent.single.bytes) as SipRequest;
        bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
        await _pump();
        final aLeg200 = aT.sent
            .map((m) => _parser.parse(m.bytes))
            .whereType<SipResponse>()
            .firstWhere((r) => r.statusCode == 200);
        final bSentBefore = bT.sent.length;

        aT.receive(
          _aLegInDialogFor200(
            'INVITE',
            aLeg200,
            branch: 'z9hG4bK-a-reinv-ph',
            cseq: 2,
            body: 'v=0\r\no=alice 3 3 IN IP4 192.0.2.10\r\n',
            contentType: 'application/sdp',
          ),
        );
        await _pump();
        final bReInvite = bT.sent
            .skip(bSentBefore)
            .map((m) => _parser.parse(m.bytes))
            .whereType<SipRequest>()
            .firstWhere((r) => r.method == 'INVITE');
        bT.receive(
          _build200ForBLegInvite(
            bReInvite,
            toTag: 'bob-tag',
            body: 'v=0\r\no=bob 4 4 IN IP4 192.0.2.20\r\n',
            contentType: 'application/sdp',
          ),
        );
        await _pump();

        expect(phases, [
          (B2buaBodyPhase.aReinviteToB, 'o=alice 3 3 IN IP4 192.0.2.10'),
          (B2buaBodyPhase.bReinviteToA, 'o=bob 4 4 IN IP4 192.0.2.20'),
        ]);
      },
    );

    test('bridges A-leg UPDATE to B-leg with body mirroring', () async {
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
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();
      final aLeg200 = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.statusCode == 200);

      final bSentBefore = bT.sent.length;
      final aSentBefore = aT.sent.length;

      const offer = 'v=0\r\no=alice 5 5 IN IP4 192.0.2.10\r\n';
      aT.receive(
        _aLegInDialogFor200(
          'UPDATE',
          aLeg200,
          branch: 'z9hG4bK-a-upd-1',
          cseq: 2,
          body: offer,
          contentType: 'application/sdp',
        ),
      );
      await _pump();

      final bUpdate = bT.sent
          .skip(bSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .firstWhere((r) => r.method == 'UPDATE');
      expect(utf8.decode(bUpdate.bodyBytes()), offer);

      const answer = 'v=0\r\no=bob 6 6 IN IP4 192.0.2.20\r\n';
      final viaLines = StringBuffer();
      for (final h in bUpdate.headersOf('via')) {
        viaLines.write('Via: ${h.value()}\r\n');
      }
      bT.receive(
        'SIP/2.0 200 OK\r\n'
        '$viaLines'
        'From: ${bUpdate.firstHeader('from')!.value()}\r\n'
        'To: ${bUpdate.firstHeader('to')!.value()};tag=bob-tag\r\n'
        'Call-ID: ${bUpdate.callId}\r\n'
        'CSeq: ${bUpdate.firstHeader('cseq')!.value()}\r\n'
        'Content-Type: application/sdp\r\n'
        'Content-Length: ${utf8.encode(answer).length}\r\n\r\n$answer',
      );
      await _pump();

      final aUpdate200 = aT.sent
          .skip(aSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere(
            (r) => r.statusCode == 200 && r.parseCSeq().method == 'UPDATE',
          );
      expect(utf8.decode(aUpdate200.bodyBytes()), answer);
    });

    test('gives every bridged in-dialog request its own branch', () async {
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
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();
      final aLeg200 = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.statusCode == 200);

      final branches = <String>[];
      for (final cseq in [2, 3]) {
        final bSentBefore = bT.sent.length;
        aT.receive(
          _aLegInDialogFor200(
            'UPDATE',
            aLeg200,
            branch: 'z9hG4bK-a-upd-$cseq',
            cseq: cseq,
          ),
        );
        await _pump();
        final bUpdate = bT.sent
            .skip(bSentBefore)
            .map((m) => _parser.parse(m.bytes))
            .whereType<SipRequest>()
            .firstWhere((r) => r.method == 'UPDATE');
        branches.add(bUpdate.parseVias().first.branch!);
        final viaLines = StringBuffer();
        for (final h in bUpdate.headersOf('via')) {
          viaLines.write('Via: ${h.value()}\r\n');
        }
        bT.receive(
          'SIP/2.0 200 OK\r\n'
          '$viaLines'
          'From: ${bUpdate.firstHeader('from')!.value()}\r\n'
          'To: ${bUpdate.firstHeader('to')!.value()};tag=bob-tag\r\n'
          'Call-ID: ${bUpdate.callId}\r\n'
          'CSeq: ${bUpdate.firstHeader('cseq')!.value()}\r\n'
          'Content-Length: 0\r\n\r\n',
        );
        await _pump();
      }

      expect(branches.toSet(), hasLength(2), reason: '$branches');
      expect(branches, everyElement(startsWith('z9hG4bK')));
    });

    test('refreshes peer remote target from re-INVITE 2xx Contact', () async {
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

      // 1. Establish the call.
      aT.receive(_aLegInvite());
      await _pump();
      final bInvite = _parser.parse(bT.sent.single.bytes) as SipRequest;
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();
      final aLeg200 = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.statusCode == 200);

      // 2. Caller sends a re-INVITE.
      aT.receive(
        _aLegInDialogFor200(
          'INVITE',
          aLeg200,
          branch: 'z9hG4bK-a-reinv-2',
          cseq: 2,
          body: 'v=0\r\no=alice 9 9 IN IP4 192.0.2.10\r\n',
          contentType: 'application/sdp',
        ),
      );
      await _pump();
      final bReInvite = bT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .lastWhere((r) => r.method == 'INVITE');

      // 3. Callee answers with a NEW Contact (target refresh).
      bT.receive(
        _build200ForBLegInvite(
          bReInvite,
          toTag: 'bob-tag',
          contact: '<sip:bob@192.0.2.99:5070>',
        ),
      );
      await _pump();

      // 4. Caller hangs up. The B2BUA's forwarded BYE on the B-leg
      //    must target the refreshed contact, not the original.
      final bSentBefore = bT.sent.length;
      aT.receive(_aLegByeFor200(aLeg200, branch: 'z9hG4bK-a-bye-tr', cseq: 3));
      await _pump();

      final bBye = bT.sent
          .skip(bSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .firstWhere((r) => r.method == 'BYE');
      expect(
        bBye.requestUri.toString(),
        'sip:bob@192.0.2.99:5070',
        reason: 'BYE must use the refreshed remote target',
      );
    });

    test('bridges A-leg REFER to B-leg and mirrors 202 Accepted', () async {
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
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();
      final aLeg200 = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.statusCode == 200);

      final bSentBefore = bT.sent.length;
      final aSentBefore = aT.sent.length;

      aT.receive(
        _aLegInDialogFor200(
          'REFER',
          aLeg200,
          branch: 'z9hG4bK-a-ref-1',
          cseq: 2,
          extraHeaders: const [
            MapEntry('Refer-To', '<sip:carol@example.com>'),
            MapEntry('Referred-By', '<sip:alice@example.com>'),
          ],
        ),
      );
      await _pump();

      final bRefer = bT.sent
          .skip(bSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .firstWhere((r) => r.method == 'REFER');
      expect(
        bRefer.callId,
        bInvite.callId,
        reason: 'REFER rides the established B-leg dialog',
      );
      expect(
        bRefer.firstHeader('refer-to')?.value(),
        '<sip:carol@example.com>',
        reason: 'Refer-To must be forwarded verbatim',
      );
      expect(
        bRefer.firstHeader('referred-by')?.value(),
        '<sip:alice@example.com>',
      );

      bT.receive(
        _build200ForBLegRequest(
          bRefer,
          toTag: 'bob-tag',
          status: 202,
          reason: 'Accepted',
        ),
      );
      await _pump();

      final aRefer202 = aT.sent
          .skip(aSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.parseCSeq().method == 'REFER');
      expect(aRefer202.statusCode, 202);
      expect(aRefer202.reasonPhrase, 'Accepted');
    });

    test('rejects A-leg REFER without Refer-To with 400', () async {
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
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();
      final aLeg200 = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.statusCode == 200);

      final bSentBefore = bT.sent.length;
      final aSentBefore = aT.sent.length;

      aT.receive(
        _aLegInDialogFor200(
          'REFER',
          aLeg200,
          branch: 'z9hG4bK-a-ref-bad',
          cseq: 2,
        ),
      );
      await _pump();

      // No REFER forwarded to the B leg.
      final bNewRefers = bT.sent
          .skip(bSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .where((r) => r.method == 'REFER');
      expect(bNewRefers, isEmpty);

      // A leg sees 400 for its REFER.
      final aRefer400 = aT.sent
          .skip(aSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.parseCSeq().method == 'REFER');
      expect(aRefer400.statusCode, 400);
    });

    test('relays B-leg NOTIFY (refer sipfrag) to A-leg', () async {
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
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();

      final aSentBefore = aT.sent.length;

      // Callee sends a NOTIFY into the established dialog carrying a
      // sipfrag, as it would after accepting a REFER (RFC 3515 §2.4.4).
      const sipfrag = 'SIP/2.0 200 OK\r\n';
      bT.receive(
        _bLegInDialogFromCallee(
          'NOTIFY',
          bInvite,
          calleeTag: 'bob-tag',
          branch: 'z9hG4bK-b-notif-1',
          cseq: 1,
          body: sipfrag,
          contentType: 'message/sipfrag;version=2.0',
          extraHeaders: const [
            MapEntry('Event', 'refer'),
            MapEntry('Subscription-State', 'terminated;reason=noresource'),
          ],
        ),
      );
      await _pump();

      final aNotify = aT.sent
          .skip(aSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .firstWhere((r) => r.method == 'NOTIFY');
      expect(
        aNotify.callId,
        'a-call-1',
        reason: 'NOTIFY rides the established A-leg dialog',
      );
      expect(aNotify.firstHeader('event')?.value(), 'refer');
      expect(
        aNotify.firstHeader('subscription-state')?.value(),
        'terminated;reason=noresource',
      );
      expect(utf8.decode(aNotify.bodyBytes()), sipfrag);
      expect(
        aNotify.firstHeader('content-type')?.value(),
        'message/sipfrag;version=2.0',
      );
    });

    test('rejects B-leg NOTIFY without Event header with 400', () async {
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
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();

      final aSentBefore = aT.sent.length;
      final bSentBefore = bT.sent.length;

      bT.receive(
        _bLegInDialogFromCallee(
          'NOTIFY',
          bInvite,
          calleeTag: 'bob-tag',
          branch: 'z9hG4bK-b-notif-bad',
          cseq: 1,
          extraHeaders: const [MapEntry('Subscription-State', 'active')],
        ),
      );
      await _pump();

      // No NOTIFY forwarded to the A leg.
      final aNewNotify = aT.sent
          .skip(aSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .where((r) => r.method == 'NOTIFY');
      expect(aNewNotify, isEmpty);

      // B leg sees 400 for its NOTIFY.
      final bNotify400 = bT.sent
          .skip(bSentBefore)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.parseCSeq().method == 'NOTIFY');
      expect(bNotify400.statusCode, 400);
    });
  });

  group('B2bua routing decisions', () {
    late _FakeTransport aT;
    late _FakeTransport bT;
    late FakeScheduler sched;
    B2bua? b2bua;

    final peer1 = Endpoint(
      address: InternetAddress('192.0.2.21'),
      port: 5060,
      protocol: TransportProtocol.udp,
    );
    final peer2 = Endpoint(
      address: InternetAddress('192.0.2.22'),
      port: 5060,
      protocol: TransportProtocol.udp,
    );
    final peer3 = Endpoint(
      address: InternetAddress('192.0.2.23'),
      port: 5060,
      protocol: TransportProtocol.udp,
    );

    B2buaRoute to(Endpoint ep, {Duration? ringTimeout}) => B2buaRoute(
      destination: ep,
      requestUri: SipUri.parse('sip:bob@${ep.address.address}:5060'),
      to: NameAddr.parse('<sip:bob@b2bua.test>'),
      ringTimeout: ringTimeout,
    );

    Future<void> start(B2buaRouteFn route, {Duration? ringTimeout}) async {
      b2bua = B2bua(
        aTransport: aT,
        bTransport: bT,
        aLocalContact: _aContact,
        bLocalContact: _bContact,
        routeInvite: route,
        scheduler: sched,
        ringTimeout: ringTimeout,
      );
      await b2bua!.start();
    }

    List<SipResponse> aResponses(bool Function(int code) where) => aT.sent
        .map((m) => _parser.parse(m.bytes))
        .whereType<SipResponse>()
        .where((r) => where(r.statusCode))
        .toList();

    List<SipResponse> aFinals() => aResponses((c) => c >= 200);

    // Distinct B-leg INVITEs (retransmissions share a branch).
    List<SipRequest> bInvites([Endpoint? dest]) {
      final seen = <String>{};
      return bT.sent
          .where((m) => dest == null || m.dest == dest)
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .where(
            (r) =>
                r.method == 'INVITE' && seen.add(r.parseVias().first.branch!),
          )
          .toList();
    }

    List<SipRequest> bRequestsFor(SipRequest invite, String method) => bT.sent
        .map((m) => _parser.parse(m.bytes))
        .whereType<SipRequest>()
        .where((r) => r.method == method && r.callId == invite.callId)
        .toList();

    void respond(SipRequest invite, int code, String reason, String tag) {
      bT.receive(
        code >= 200 && code < 300
            ? _build200ForBLegInvite(invite, toTag: tag)
            : _buildNonFinalForBLegInvite(
                invite,
                code: code,
                reason: reason,
                toTag: tag,
              ),
      );
    }

    setUp(() {
      aT = _FakeTransport(localEndpoint: _aLocalEp, defaultPeer: _aPeerEp);
      bT = _FakeTransport(localEndpoint: _bLocalEp, defaultPeer: _bPeerEp);
      sched = FakeScheduler();
    });

    tearDown(() async {
      await b2bua?.stop();
      b2bua = null;
      await aT.close();
      await bT.close();
    });

    test('B2buaReject answers the A-leg with its status and headers', () async {
      await start(
        (_) => const B2buaReject(
          407,
          'Proxy Authentication Required',
          extraHeaders: [
            MapEntry('Proxy-Authenticate', 'Digest realm="pbx", nonce="n1"'),
          ],
        ),
      );

      aT.receive(_aLegInvite());
      await _pump();

      expect(bT.sent, isEmpty);
      final fin = aFinals().single;
      expect(fin.statusCode, 407);
      expect(fin.parseProxyAuthenticates().single.params['realm'], 'pbx');
    });

    test(
      'ring timeout CANCELs the B-leg and answers the A-leg with 480',
      () async {
        await start((_) => to(peer1), ringTimeout: const Duration(seconds: 5));
        aT.receive(_aLegInvite());
        await _pump();
        final invite = bInvites().single;
        respond(invite, 180, 'Ringing', 't1');
        await _pump();
        expect(aFinals(), isEmpty);

        sched.advance(const Duration(seconds: 5));
        await _pump();
        expect(bRequestsFor(invite, 'CANCEL'), hasLength(1));

        respond(invite, 487, 'Request Terminated', 't1');
        await _pump();
        expect(aFinals().single.statusCode, 480);
      },
    );

    test('cancelPending CANCELs the B-leg and the A-leg gets 487', () async {
      await start((_) => to(peer1));
      aT.receive(_aLegInvite(callId: 'pending-1'));
      await _pump();
      expect(b2bua!.pendingCallIds, ['pending-1']);

      expect(await b2bua!.cancelPending('unknown'), isFalse);
      expect(await b2bua!.cancelPending('pending-1'), isTrue);
      await _pump();
      final invite = bInvites().single;
      expect(bRequestsFor(invite, 'CANCEL'), hasLength(1));

      respond(invite, 487, 'Request Terminated', 't1');
      await _pump();
      expect(aFinals().single.statusCode, 487);
      expect(b2bua!.pendingCallIds, isEmpty);
    });

    test(
      'a CANCEL that wrongly carries a To-tag still cancels the call',
      () async {
        await start((_) => to(peer1));
        final aInvite = _aLegInvite(callId: 'tagged-cancel');
        aT.receive(aInvite);
        await _pump();
        final invite = bInvites().single;
        respond(invite, 180, 'Ringing', 't1');
        await _pump();

        final aRequest =
            _parser.parse(Uint8List.fromList(utf8.encode(aInvite)))
                as SipRequest;
        final aTag = aResponses((c) => c == 180).single.parseTo().tag;
        aT.receive(
          _aLegCancelFor(aRequest).replaceFirst(
            'To: "Bob" <sip:bob@b2bua.test>',
            'To: "Bob" <sip:bob@b2bua.test>;tag=$aTag',
          ),
        );
        await _pump();

        expect(bRequestsFor(invite, 'CANCEL'), hasLength(1));
        expect(aResponses((c) => c == 481), isEmpty);
      },
    );

    group('callEvents', () {
      late List<B2buaCallEvent> events;

      Future<void> startWithEvents(
        B2buaRouteFn route, {
        Duration? ringTimeout,
      }) async {
        await start(route, ringTimeout: ringTimeout);
        events = [];
        b2bua!.callEvents.listen(events.add);
      }

      Future<SipRequest> answeredCall() async {
        await startWithEvents((_) => to(peer1));
        aT.receive(_aLegInvite(callId: 'ev-1'));
        await _pump();
        final invite = bInvites().single;
        respond(invite, 200, 'OK', 't1');
        await _pump();
        return invite;
      }

      test('answered, then hung up by the caller', () async {
        await answeredCall();
        final aLeg200 = aResponses((c) => c == 200).single;

        aT.receive(_aLegByeFor200(aLeg200));
        await _pump();

        expect(events.map((e) => '$e'), [
          'B2buaCallAnswered(ev-1)',
          'B2buaCallEnded(ev-1, callerHangup)',
        ]);
      });

      test('answered, then hung up by the callee', () async {
        final invite = await answeredCall();

        bT.receive(_bLegByeFromCallee(invite, calleeTag: 't1'));
        await _pump();

        expect(
          (events.last as B2buaCallEnded).reason,
          B2buaEndReason.calleeHangup,
        );
      });

      test('a route rejection ends the call with its status', () async {
        await startWithEvents((_) => const B2buaReject(407, 'Auth'));

        aT.receive(_aLegInvite(callId: 'ev-2'));
        await _pump();

        expect(events.map((e) => '$e'), [
          'B2buaCallEnded(ev-2, rejected, 407)',
        ]);
      });

      test('a ring timeout ends the call as noAnswer', () async {
        await startWithEvents(
          (_) => to(peer1),
          ringTimeout: const Duration(seconds: 5),
        );
        aT.receive(_aLegInvite(callId: 'ev-3'));
        await _pump();
        final invite = bInvites().single;
        respond(invite, 180, 'Ringing', 't1');
        await _pump();

        sched.advance(const Duration(seconds: 5));
        await _pump();
        respond(invite, 487, 'Request Terminated', 't1');
        await _pump();

        expect(events.map((e) => '$e'), [
          'B2buaCallEnded(ev-3, noAnswer, 480)',
        ]);
      });

      test('cancelPending ends the call as cancelled', () async {
        await startWithEvents((_) => to(peer1));
        aT.receive(_aLegInvite(callId: 'ev-4'));
        await _pump();

        await b2bua!.cancelPending('ev-4');
        await _pump();
        respond(bInvites().single, 487, 'Request Terminated', 't1');
        await _pump();

        expect(events.map((e) => '$e'), [
          'B2buaCallEnded(ev-4, cancelled, 487)',
        ]);
      });
    });

    group('parallel fork', () {
      test('first 2xx wins, the other target is CANCELled', () async {
        await start((_) => B2buaFork(targets: [to(peer1), to(peer2)]));
        aT.receive(_aLegInvite());
        await _pump();
        final inv1 = bInvites(peer1).single;
        final inv2 = bInvites(peer2).single;
        expect(inv1.callId, isNot(inv2.callId));

        respond(inv1, 180, 'Ringing', 't1');
        respond(inv2, 180, 'Ringing', 't2');
        await _pump();
        expect(aResponses((c) => c == 180), hasLength(1));

        respond(inv2, 200, 'OK', 't2');
        await _pump();
        expect(aFinals().single.statusCode, 200);
        expect(bRequestsFor(inv2, 'ACK'), hasLength(1));
        expect(bRequestsFor(inv1, 'CANCEL'), hasLength(1));
        expect(bRequestsFor(inv2, 'CANCEL'), isEmpty);
      });

      test(
        'a late 2xx from a losing target is ACKed and released with BYE',
        () async {
          await start((_) => B2buaFork(targets: [to(peer1), to(peer2)]));
          aT.receive(_aLegInvite());
          await _pump();
          final inv1 = bInvites(peer1).single;
          final inv2 = bInvites(peer2).single;

          respond(inv2, 200, 'OK', 't2');
          await _pump();
          respond(inv1, 200, 'OK', 't1');
          await _pump();

          expect(aFinals().single.statusCode, 200);
          expect(bRequestsFor(inv1, 'ACK'), hasLength(1));
          expect(bRequestsFor(inv1, 'BYE'), hasLength(1));
          expect(bRequestsFor(inv2, 'BYE'), isEmpty);
        },
      );

      test(
        'when every target fails the A-leg gets the best response',
        () async {
          await start((_) => B2buaFork(targets: [to(peer1), to(peer2)]));
          aT.receive(_aLegInvite());
          await _pump();

          respond(bInvites(peer1).single, 503, 'Service Unavailable', 't1');
          respond(bInvites(peer2).single, 486, 'Busy Here', 't2');
          await _pump();

          expect(aFinals().single.statusCode, 486);
        },
      );

      test('a 6xx ends the fork at once and CANCELs the rest', () async {
        await start((_) => B2buaFork(targets: [to(peer1), to(peer2)]));
        aT.receive(_aLegInvite());
        await _pump();
        final inv2 = bInvites(peer2).single;

        respond(bInvites(peer1).single, 603, 'Decline', 't1');
        await _pump();

        expect(aFinals().single.statusCode, 603);
        expect(bRequestsFor(inv2, 'CANCEL'), hasLength(1));
      });

      test('fork ring timeout CANCELs everyone and answers 480', () async {
        await start(
          (_) => B2buaFork(
            targets: [to(peer1), to(peer2)],
            ringTimeout: const Duration(seconds: 10),
          ),
        );
        aT.receive(_aLegInvite());
        await _pump();
        final inv1 = bInvites(peer1).single;
        final inv2 = bInvites(peer2).single;
        respond(inv1, 180, 'Ringing', 't1');
        respond(inv2, 180, 'Ringing', 't2');
        await _pump();

        sched.advance(const Duration(seconds: 10));
        await _pump();
        expect(bRequestsFor(inv1, 'CANCEL'), hasLength(1));
        expect(bRequestsFor(inv2, 'CANCEL'), hasLength(1));

        respond(inv1, 487, 'Request Terminated', 't1');
        respond(inv2, 487, 'Request Terminated', 't2');
        await _pump();
        expect(aFinals().single.statusCode, 480);
      });

      test('A-leg CANCEL reaches every target', () async {
        await start((_) => B2buaFork(targets: [to(peer1), to(peer2)]));
        final aInvite = _aLegInvite();
        aT.receive(aInvite);
        await _pump();

        aT.receive(
          _aLegCancelFor(
            _parser.parse(Uint8List.fromList(utf8.encode(aInvite)))
                as SipRequest,
          ),
        );
        await _pump();
        final inv1 = bInvites(peer1).single;
        final inv2 = bInvites(peer2).single;
        expect(bRequestsFor(inv1, 'CANCEL'), hasLength(1));
        expect(bRequestsFor(inv2, 'CANCEL'), hasLength(1));

        respond(inv1, 487, 'Request Terminated', 't1');
        respond(inv2, 487, 'Request Terminated', 't2');
        await _pump();
        expect(aResponses((c) => c == 487), hasLength(1));
      });
    });

    group('sequential fork', () {
      test('moves to the next target after a failure', () async {
        await start(
          (_) => B2buaFork(
            targets: [to(peer1), to(peer2)],
            mode: B2buaForkMode.sequential,
          ),
        );
        aT.receive(_aLegInvite());
        await _pump();
        expect(bInvites(peer2), isEmpty);

        respond(bInvites(peer1).single, 486, 'Busy Here', 't1');
        await _pump();
        final inv2 = bInvites(peer2).single;
        respond(inv2, 200, 'OK', 't2');
        await _pump();

        expect(aFinals().single.statusCode, 200);
      });

      test('a per-target ring timeout skips to the next target', () async {
        await start(
          (_) => B2buaFork(
            targets: [
              to(peer1, ringTimeout: const Duration(seconds: 5)),
              to(peer2),
            ],
            mode: B2buaForkMode.sequential,
          ),
        );
        aT.receive(_aLegInvite());
        await _pump();
        final inv1 = bInvites(peer1).single;
        respond(inv1, 180, 'Ringing', 't1');
        await _pump();

        sched.advance(const Duration(seconds: 5));
        await _pump();
        expect(bRequestsFor(inv1, 'CANCEL'), hasLength(1));
        respond(inv1, 487, 'Request Terminated', 't1');
        await _pump();

        respond(bInvites(peer2).single, 486, 'Busy Here', 't2');
        await _pump();
        expect(aFinals().single.statusCode, 486);
      });

      test('a 6xx stops the hunt', () async {
        await start(
          (_) => B2buaFork(
            targets: [to(peer1), to(peer2)],
            mode: B2buaForkMode.sequential,
          ),
        );
        aT.receive(_aLegInvite());
        await _pump();

        respond(bInvites(peer1).single, 600, 'Busy Everywhere', 't1');
        await _pump();

        expect(bInvites(peer2), isEmpty);
        expect(aFinals().single.statusCode, 600);
      });
    });

    group('hunt', () {
      B2buaHunt hunt(
        Set<B2buaHuntOutcome> when, {
        Duration first = const Duration(seconds: 5),
      }) => B2buaHunt(
        stages: [
          B2buaHuntStage(targets: [to(peer1)], ringTimeout: first),
          B2buaHuntStage(targets: [to(peer2)], when: when),
        ],
      );

      test('moves on when the first stage is not answered in time', () async {
        final events = <B2buaCallEvent>[];
        final second = to(peer2);
        await start(
          (_) => B2buaHunt(
            stages: [
              B2buaHuntStage(
                targets: [to(peer1)],
                ringTimeout: const Duration(seconds: 5),
              ),
              B2buaHuntStage(
                targets: [second],
                when: {B2buaHuntOutcome.noAnswer},
              ),
            ],
          ),
        );
        b2bua!.callEvents.listen(events.add);
        aT.receive(_aLegInvite());
        await _pump();
        final inv1 = bInvites(peer1).single;
        respond(inv1, 180, 'Ringing', 't1');
        await _pump();
        expect(bInvites(peer2), isEmpty);

        sched.advance(const Duration(seconds: 5));
        await _pump();
        expect(bRequestsFor(inv1, 'CANCEL'), hasLength(1));
        respond(inv1, 487, 'Request Terminated', 't1');
        await _pump();
        respond(bInvites(peer2).single, 200, 'OK', 't2');
        await _pump();

        expect(aFinals().single.statusCode, 200);
        expect(
          (events.whereType<B2buaCallAnswered>().single).target,
          same(second),
        );
      });

      test('moves on when the first stage is busy', () async {
        await start((_) => hunt({B2buaHuntOutcome.busy}));
        aT.receive(_aLegInvite());
        await _pump();

        respond(bInvites(peer1).single, 486, 'Busy Here', 't1');
        await _pump();
        respond(bInvites(peer2).single, 200, 'OK', 't2');
        await _pump();

        expect(aFinals().single.statusCode, 200);
      });

      test('skips a stage the outcome does not lead to', () async {
        await start(
          (_) => B2buaHunt(
            stages: [
              B2buaHuntStage(targets: [to(peer1)]),
              B2buaHuntStage(
                targets: [to(peer2)],
                when: {B2buaHuntOutcome.noAnswer},
              ),
              B2buaHuntStage(
                targets: [to(peer3)],
                when: {B2buaHuntOutcome.busy},
              ),
            ],
          ),
        );
        aT.receive(_aLegInvite());
        await _pump();

        respond(bInvites(peer1).single, 486, 'Busy Here', 't1');
        await _pump();

        expect(bInvites(peer2), isEmpty);
        respond(bInvites(peer3).single, 200, 'OK', 't3');
        await _pump();
        expect(aFinals().single.statusCode, 200);
      });

      test('ends with the last stage rung when the rest are skipped', () async {
        await start((_) => hunt({B2buaHuntOutcome.noAnswer}));
        aT.receive(_aLegInvite());
        await _pump();

        respond(bInvites(peer1).single, 486, 'Busy Here', 't1');
        await _pump();

        expect(bInvites(peer2), isEmpty);
        expect(aFinals().single.statusCode, 486);
      });

      test('a last stage that times out answers with noAnswerStatus', () async {
        await start(
          (_) => B2buaHunt(
            stages: [
              B2buaHuntStage(
                targets: [to(peer1)],
                ringTimeout: const Duration(seconds: 5),
              ),
            ],
          ),
        );
        aT.receive(_aLegInvite());
        await _pump();
        final inv1 = bInvites(peer1).single;

        sched.advance(const Duration(seconds: 5));
        await _pump();
        respond(inv1, 487, 'Request Terminated', 't1');
        await _pump();

        expect(aFinals().single.statusCode, 480);
      });

      test('a 6xx ends the hunt', () async {
        await start((_) => hunt({...B2buaHuntOutcome.values}));
        aT.receive(_aLegInvite());
        await _pump();

        respond(bInvites(peer1).single, 603, 'Decline', 't1');
        await _pump();

        expect(bInvites(peer2), isEmpty);
        expect(aFinals().single.statusCode, 603);
      });
    });
  });

  group('B2bua on one shared transport', () {
    late _FakeTransport t;
    late B2bua b2bua;

    setUp(() async {
      t = _FakeTransport(localEndpoint: _aLocalEp, defaultPeer: _aPeerEp);
      b2bua = B2bua(
        aTransport: t,
        bTransport: t,
        aLocalContact: _aContact,
        bLocalContact: _aContact,
        routeInvite: (_) async => B2buaRoute(
          destination: _bPeerEp,
          requestUri: SipUri.parse('sip:bob@192.0.2.20:5060'),
          to: NameAddr.parse('<sip:bob@192.0.2.20:5060>'),
        ),
      );
      await b2bua.start();
    });

    tearDown(() async {
      await b2bua.stop();
      await t.close();
    });

    List<SipMessage> sentTo(Endpoint dest) => t.sent
        .where((m) => m.dest == dest)
        .map((m) => _parser.parse(m.bytes))
        .toList();

    Future<SipRequest> establish() async {
      t.receive(_aLegInvite());
      await _pump();
      final bInvite = sentTo(
        _bPeerEp,
      ).whereType<SipRequest>().singleWhere((r) => r.method == 'INVITE');
      t.receive(
        _build200ForBLegInvite(bInvite, toTag: 'bob-tag'),
        from: _bPeerEp,
      );
      await _pump();
      return bInvite;
    }

    test('callee BYE reaches the B side, retransmissions stay there', () async {
      final bInvite = await establish();
      final bye = _bLegByeFromCallee(bInvite, calleeTag: 'bob-tag');

      t.receive(bye, from: _bPeerEp);
      await _pump();
      final byeToCaller = sentTo(
        _aPeerEp,
      ).whereType<SipRequest>().singleWhere((r) => r.method == 'BYE');
      t.receive(_build200ForBLegRequest(byeToCaller), from: _aPeerEp);
      await _pump();

      // Retransmitted after the dialog is gone: still the B-side
      // server transaction's job, so no 481 from the A side.
      t.receive(bye, from: _bPeerEp);
      await _pump();

      final toCallee = sentTo(_bPeerEp)
          .whereType<SipResponse>()
          .where((r) => r.parseCSeq().method == 'BYE')
          .map((r) => r.statusCode)
          .toList();
      expect(toCallee, isNotEmpty);
      expect(toCallee, everyElement(200));
    });

    test('caller BYE is bridged to the callee', () async {
      await establish();
      final aLeg200 = sentTo(
        _aPeerEp,
      ).whereType<SipResponse>().firstWhere((r) => r.statusCode == 200);

      t.receive(_aLegByeFor200(aLeg200));
      await _pump();

      expect(
        sentTo(
          _bPeerEp,
        ).whereType<SipRequest>().where((r) => r.method == 'BYE'),
        hasLength(1),
      );
    });
  });
}
