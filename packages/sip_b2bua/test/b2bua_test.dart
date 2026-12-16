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
  String from = '"Alice" <sip:alice@atlanta.example>;tag=alice',
}) {
  final ct = contentType == null ? '' : 'Content-Type: $contentType\r\n';
  return 'INVITE sip:bob@b2bua.test SIP/2.0\r\n'
      'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=$branch\r\n'
      'Max-Forwards: 70\r\n'
      'From: $from\r\n'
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
  String body = '',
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
      '${body.isEmpty ? '' : 'Contact: <sip:bob@192.0.2.20:5060>\r\n'
                'Content-Type: application/sdp\r\n'}'
      'Content-Length: ${utf8.encode(body).length}\r\n\r\n$body';
}

/// A 200 OK (with an optional SDP body) for an in-dialog request the
/// B2BUA sent to either party.
String _okFor(SipRequest req, {String body = ''}) {
  final viaLines = StringBuffer();
  for (final h in req.headersOf('via')) {
    viaLines.write('Via: ${h.value()}\r\n');
  }
  final ct = body.isEmpty ? '' : 'Content-Type: application/sdp\r\n';
  return 'SIP/2.0 200 OK\r\n'
      '$viaLines'
      'From: ${req.firstHeader('from')!.value()}\r\n'
      'To: ${req.firstHeader('to')!.value()}\r\n'
      'Call-ID: ${req.callId}\r\n'
      'CSeq: ${req.firstHeader('cseq')!.value()}\r\n'
      'Contact: <sip:peer@192.0.2.99:5060>\r\n'
      '${ct}Content-Length: ${utf8.encode(body).length}\r\n\r\n$body';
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

    test('every branch and Call-ID it creates comes from its factories',
        () async {
      // A dispatcher in front of several B2BUAs routes by these tags.
      var n = 0;
      b2bua = B2bua(
        aTransport: aT,
        bTransport: bT,
        aLocalContact: _aContact,
        bLocalContact: _bContact,
        branchFactory: () => 'w7-b${n++}',
        callIdFactory: () => 'w7.c${n++}',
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
      expect(bInvite.callId, startsWith('w7.c'));
      expect(bInvite.parseVias().first.branch, startsWith('z9hG4bKw7-b'));
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();

      final aCallId =
          (_parser.parse(Uint8List.fromList(utf8.encode(_aLegInvite())))
                  as SipRequest)
              .callId!;
      final before = (aT.sent.length, bT.sent.length);
      unawaited(b2bua.hangup(aCallId));
      await _pump();
      final created = [
        ...aT.sent.skip(before.$1),
        ...bT.sent.skip(before.$2 - 1), // the B-leg ACK and BYE
      ].map((m) => _parser.parse(m.bytes)).whereType<SipRequest>().toList();
      expect(created.map((r) => r.method), containsAll(['ACK', 'BYE']));
      for (final r in created) {
        expect(r.parseVias().first.branch, startsWith('z9hG4bKw7-b'),
            reason: '${r.method} ${r.callId}');
      }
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

    test('a route and a request can choose the Contact for a call', () async {
      b2bua = B2bua(
        aTransport: aT,
        bTransport: bT,
        aLocalContact: _aContact,
        bLocalContact: _bContact,
        contactForRequest: (req, _) =>
            SipUri.parse(req.requestUri).host == 'b2bua.test'
                ? NameAddr.parse('<sip:pbx@customer1.example.com>')
                : null,
        routeInvite: (_) async => B2buaRoute(
          destination: _bPeerEp,
          requestUri: SipUri.parse('sip:bob@192.0.2.20:5060'),
          to: NameAddr.parse('<sip:bob@192.0.2.20:5060>'),
          contact: NameAddr.parse('<sip:pbx@customer2.example.com>'),
        ),
      );
      await b2bua.start();

      aT.receive(_aLegInvite());
      await _pump();
      final bInvite = _parser.parse(bT.sent.single.bytes) as SipRequest;
      expect(bInvite.firstHeader('contact')?.value(),
          '<sip:pbx@customer2.example.com>');
      bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
      await _pump();

      final aOk = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.statusCode == 200);
      expect(aOk.firstHeader('contact')?.value(),
          '<sip:pbx@customer1.example.com>');
    });

    for (final answers in [false, true]) {
      test('relays and reports an INFO (DTMF)'
          '${answers ? ', answering it itself' : ''}', () async {
        b2bua = B2bua(
          aTransport: aT,
          bTransport: bT,
          aLocalContact: _aContact,
          bLocalContact: _bContact,
          answersInfo:
              answers
                  ? (ct) => ct?.startsWith('application/dtmf') ?? false
                  : null,
          routeInvite:
              (_) async => B2buaRoute(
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
        final bInvite = _parser.parse(bT.sent.single.bytes) as SipRequest;
        bT.receive(_build200ForBLegInvite(bInvite, toTag: 'bob-tag'));
        await _pump();
        final aSentBefore = aT.sent.length;
        final bSentBefore = bT.sent.length;

        const dtmf = 'Signal=5\r\nDuration=160\r\n';
        bT.receive(
          _bLegInDialogFromCallee(
            'INFO',
            bInvite,
            calleeTag: 'bob-tag',
            branch: 'z9hG4bK-b-info-1',
            cseq: 2,
            body: dtmf,
            contentType: 'application/dtmf-relay',
          ),
        );
        await _pump();

        final info = events.whereType<B2buaCallInfo>().single;
        expect(info.aCallId, 'a-call-1');
        expect(info.fromCaller, isFalse);
        expect(info.contentType, 'application/dtmf-relay');
        expect(utf8.decode(info.body), dtmf);

        final aInfo = aT.sent
            .skip(aSentBefore)
            .map((m) => _parser.parse(m.bytes))
            .whereType<SipRequest>()
            .firstWhere((r) => r.method == 'INFO');
        expect(aInfo.callId, 'a-call-1');
        expect(utf8.decode(aInfo.bodyBytes()), dtmf);
        expect(
          aInfo.firstHeader('content-type')?.value(),
          'application/dtmf-relay',
        );

        // The caller doesn't take INFO.
        aT.receive(
          _build200ForBLegRequest(
            aInfo,
            status: 415,
            reason: 'Unsupported Media Type',
          ),
        );
        await _pump();
        final answer = bT.sent
            .skip(bSentBefore)
            .map((m) => _parser.parse(m.bytes))
            .whereType<SipResponse>()
            .firstWhere((r) => r.parseCSeq().method == 'INFO');
        expect(answer.statusCode, answers ? 200 : 415);
      });
    }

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
    var pickupEvents = <B2buaCallEvent>[];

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

    Future<void> start(
      B2buaRouteFn route, {
      Duration? ringTimeout,
      NameAddr Function(Endpoint peer)? contactFor,
      String Function(Endpoint peer)? allowFor,
      B2buaBodyRewriter? bodyRewriter,
    }) async {
      b2bua = B2bua(
        aTransport: aT,
        bTransport: bT,
        aLocalContact: _aContact,
        bLocalContact: _bContact,
        routeInvite: route,
        scheduler: sched,
        ringTimeout: ringTimeout,
        contactFor: contactFor,
        allowFor: allowFor,
        bodyRewriter: bodyRewriter,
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

    test('answers out-of-dialog OPTIONS with 200 and Allow', () async {
      await start((_) => to(peer1));
      aT.receive(
        'OPTIONS sip:b2bua.test SIP/2.0\r\n'
        'Via: SIP/2.0/TLS 192.0.2.99:5061;branch=z9hG4bK-opt-1\r\n'
        'Max-Forwards: 70\r\n'
        'From: <sip:sbc@sbc.test>;tag=sbc\r\n'
        'To: <sip:b2bua.test>\r\n'
        'Call-ID: opt-1\r\n'
        'CSeq: 1 OPTIONS\r\n'
        'Content-Length: 0\r\n\r\n',
      );
      await _pump();

      final ok = aFinals().single;
      expect(ok.statusCode, 200);
      expect(ok.firstHeader('allow')!.value(), contains('INVITE'));
      expect(bT.sent, isEmpty);
    });

    test(
      'relays early media: a 183 with SDP, then the 200 repeats it',
      () async {
        final phases = <B2buaBodyPhase>[];
        await start(
          (_) => to(peer1),
          bodyRewriter: (body, ct, callId, phase) async {
            phases.add(phase);
            return Uint8List.fromList(
              utf8.encode(utf8.decode(body).replaceAll('192.0.2.21', 'relay')),
            );
          },
        );
        aT.receive(
          _aLegInvite(
            body: 'v=0\r\nc=IN IP4 192.0.2.10\r\n',
            contentType: 'application/sdp',
          ),
        );
        await _pump();
        final invite = bInvites().single;

        bT.receive(
          _buildNonFinalForBLegInvite(invite, code: 180, reason: 'Ringing'),
        );
        bT.receive(
          _buildNonFinalForBLegInvite(
            invite,
            code: 183,
            reason: 'Session Progress',
            body: 'v=0\r\nc=IN IP4 192.0.2.21\r\n',
          ),
        );
        await _pump();
        final early = aResponses((c) => c > 100 && c < 200);
        expect(early.map((r) => r.statusCode), [180, 183]);
        expect(early.first.bodyBytes(), isEmpty);
        expect(utf8.decode(early.last.bodyBytes()), contains('c=IN IP4 relay'));
        expect(
          early.last.firstHeader('content-type')!.value(),
          'application/sdp',
        );

        bT.receive(_build200ForBLegInvite(invite, toTag: 'btag'));
        await _pump(8);
        final ok = aFinals().single;
        expect(ok.statusCode, 200);
        expect(
          utf8.decode(ok.bodyBytes()),
          contains('c=IN IP4 relay'),
          reason: 'the answer the 183 carried',
        );
        expect(phases, [
          B2buaBodyPhase.aOfferToB,
          B2buaBodyPhase.bAnswerToA,
        ], reason: 'the early answer is not rewritten twice');
      },
    );

    group('per-peer Contact and Allow', () {
      final teams = Endpoint(
        address: InternetAddress('192.0.2.50'),
        port: 5061,
        protocol: TransportProtocol.tls,
      );
      final fqdn = NameAddr.parse(
        '<sip:sbc@sbc.example.com:5061;transport=tls>',
      );
      NameAddr? contactFor(Endpoint peer) =>
          peer.protocol == TransportProtocol.tls ? fqdn : null;
      String allowFor(Endpoint peer) => peer == teams
          ? 'INVITE, ACK, CANCEL, BYE, OPTIONS'
          : B2bua.defaultAllow;

      test('the B-leg INVITE, its BYE and the A-leg 200 use them', () async {
        await start(
          (_) => B2buaRoute(
            destination: teams,
            requestUri: SipUri.parse('sip:+15550100@teams.test:5061'),
            to: NameAddr.parse('<sip:+15550100@teams.test>'),
          ),
          contactFor: (p) => contactFor(p) ?? _bContact,
          allowFor: allowFor,
        );
        aT.receive(_aLegInvite());
        await _pump();

        final invite = bInvites().single;
        expect(invite.parseContacts().single.uri.host, 'sbc.example.com');
        expect(invite.firstHeader('allow')!.value(), isNot(contains('REFER')));
        respond(invite, 200, 'OK', 'teams-tag');
        await _pump();

        final ok = aFinals().single;
        expect(ok.statusCode, 200);
        expect(ok.firstHeader('allow')!.value(), contains('REFER'));
        expect(ok.parseContacts().single.uri.host, isNot('sbc.example.com'));

        unawaited(b2bua!.hangup(ok.callId!));
        await _pump();
        final bye = bRequestsFor(invite, 'BYE').single;
        expect(bye.parseContacts().single.uri.host, 'sbc.example.com');
      });

      test('OPTIONS replies list the peer\'s methods', () async {
        await start((_) => to(peer1), allowFor: (_) => 'INVITE, BYE');
        aT.receive(
          'OPTIONS sip:b2bua.test SIP/2.0\r\n'
          'Via: SIP/2.0/TLS 192.0.2.99:5061;branch=z9hG4bK-opt-2\r\n'
          'Max-Forwards: 70\r\n'
          'From: <sip:sbc@sbc.test>;tag=sbc\r\n'
          'To: <sip:b2bua.test>\r\n'
          'Call-ID: opt-2\r\n'
          'CSeq: 1 OPTIONS\r\n'
          'Content-Length: 0\r\n\r\n',
        );
        await _pump();

        expect(aFinals().single.firstHeader('allow')!.value(), 'INVITE, BYE');
      });
    });

    test('a route puts its headers on the B-leg INVITE only', () async {
      await start(
        (_) => B2buaRoute(
          destination: peer1,
          requestUri: SipUri.parse('sip:bob@192.0.2.21:5060'),
          to: NameAddr.parse('<sip:bob@b2bua.test>'),
          headers: const [
            MapEntry('P-Asserted-Identity', '<sip:100@b2bua.test>'),
            MapEntry('Privacy', 'id'),
          ],
        ),
      );
      aT.receive(_aLegInvite());
      await _pump();

      final invite = bInvites().single;
      expect(
        invite.firstHeader('p-asserted-identity')!.value(),
        '<sip:100@b2bua.test>',
      );
      expect(invite.firstHeader('privacy')!.value(), 'id');
    });

    group('pickup', () {
      const aliceOffer =
          'v=0\r\no=alice 1 1 IN IP4 192.0.2.10\r\ns=-\r\nc=IN IP4 192.0.2.10\r\n'
          't=0 0\r\nm=audio 4000 RTP/AVP 0 8 101\r\na=rtpmap:0 PCMU/8000\r\n'
          'a=rtpmap:8 PCMA/8000\r\na=rtpmap:101 telephone-event/8000\r\n'
          'a=fmtp:101 0-15\r\na=sendrecv\r\n';
      const carolOffer =
          'v=0\r\no=carol 1 1 IN IP4 192.0.2.30\r\ns=-\r\nc=IN IP4 192.0.2.30\r\n'
          't=0 0\r\nm=audio 6000 RTP/AVP 9 8 0 96\r\na=rtpmap:9 G722/8000\r\n'
          'a=rtpmap:8 PCMA/8000\r\na=rtpmap:0 PCMU/8000\r\n'
          'a=rtpmap:96 telephone-event/8000\r\na=fmtp:96 0-16\r\n'
          'a=sendrecv\r\n';
      final carolEp = Endpoint(
        address: InternetAddress('192.0.2.30'),
        port: 5060,
        protocol: TransportProtocol.udp,
      );

      Future<SipRequest> ringBob({
        String? pickupBody,
        B2buaBodyRewriter? bodyRewriter,
      }) async {
        final events = <B2buaCallEvent>[];
        await start(
          (inbound) => (inbound.message as SipRequest).callId == 'a-call-1'
              ? to(peer1)
              : const B2buaPickup('a-call-1'),
          bodyRewriter: bodyRewriter,
        );
        b2bua!.callEvents.listen(events.add);
        aT.receive(
          _aLegInvite(body: aliceOffer, contentType: 'application/sdp'),
        );
        await _pump();
        final bobInvite = bInvites().single;
        respond(bobInvite, 180, 'Ringing', 'bob');
        await _pump();
        aT.receive(
          _aLegInvite(
            callId: 'a-call-2',
            branch: 'z9hG4bK-a-2',
            from: '<sip:carol@b2bua.test>;tag=carol',
            body: pickupBody ?? carolOffer,
            contentType: 'application/sdp',
          ),
          from: carolEp,
        );
        await _pump();
        pickupEvents = events;
        return bobInvite;
      }

      SipResponse finalFor(String callId) =>
          aFinals().where((r) => r.callId == callId).single;

      test('answers both callers with each other\'s media', () async {
        final bobInvite = await ringBob();

        expect(bRequestsFor(bobInvite, 'CANCEL'), hasLength(1));
        final toAlice = finalFor('a-call-1');
        final toCarol = finalFor('a-call-2');
        expect((toAlice.statusCode, toCarol.statusCode), (200, 200));
        final aliceAnswer = utf8.decode(toAlice.bodyBytes());
        expect(
          aliceAnswer,
          contains('m=audio 6000 RTP/AVP 8 0 96\r\n'),
          reason: "carol's numbers, no G.722",
        );
        expect(aliceAnswer, isNot(contains('G722')));
        final carolAnswer = utf8.decode(toCarol.bodyBytes());
        expect(
          carolAnswer,
          contains('m=audio 4000 RTP/AVP 8 0 101\r\n'),
          reason: "alice's numbers in carol's order",
        );
        expect(
          pickupEvents.whereType<B2buaCallAnswered>().single.pickupCallId,
          'a-call-2',
        );

        respond(bobInvite, 487, 'Request Terminated', 'bob');
        await _pump();
        expect(aFinals().where((r) => r.callId == 'a-call-1'), hasLength(1));
        expect(pickupEvents.whereType<B2buaCallEnded>(), isEmpty);

        aT.receive(_aLegByeFor200(toAlice, cseq: 9));
        await _pump();
        final bye = aT.sent
            .map((m) => _parser.parse(m.bytes))
            .whereType<SipRequest>()
            .where((r) => r.method == 'BYE')
            .single;
        expect(bye.callId, 'a-call-2', reason: "alice's BYE reaches carol");
      });

      test(
        "the rung phone's 487 doesn't beat a slow media rewrite",
        () async {
          // A media engine on another isolate (or an external rtpengine)
          // answers after the CANCELled phone's 487 arrives.
          final release = Completer<void>();
          final bobInvite = await ringBob(
            bodyRewriter: (body, ct, callId, phase) async {
              if (phase == B2buaBodyPhase.bAnswerToA &&
                  callId == 'a-call-1') {
                await release.future;
              }
              return body;
            },
          );
          expect(bRequestsFor(bobInvite, 'CANCEL'), hasLength(1));
          respond(bobInvite, 487, 'Request Terminated', 'bob');
          await _pump();
          expect(
            aFinals().where((r) => r.callId == 'a-call-1'),
            isEmpty,
            reason: 'the caller waits for the pickup, not the hunt',
          );

          release.complete();
          await _pump();
          expect(finalFor('a-call-1').statusCode, 200);
          expect(finalFor('a-call-2').statusCode, 200);
          expect(pickupEvents.whereType<B2buaCallEnded>(), isEmpty);
        },
      );

      test('a late answer from the rung phone is released', () async {
        final bobInvite = await ringBob();
        respond(bobInvite, 200, 'OK', 'bob');
        await _pump();
        expect(bRequestsFor(bobInvite, 'BYE'), hasLength(1));
        expect(aFinals().where((r) => r.callId == 'a-call-1'), hasLength(1));
      });

      test('no common codec is 488, and the call keeps ringing', () async {
        final bobInvite = await ringBob(
          pickupBody: carolOffer
              .replaceAll(' 9 8 0 96', ' 9')
              .replaceAll(RegExp(r'a=rtpmap:(8|0|96)[^\r]*\r\n'), ''),
        );
        expect(finalFor('a-call-2').statusCode, 488);
        expect(bRequestsFor(bobInvite, 'CANCEL'), isEmpty);
        expect(aFinals().where((r) => r.callId == 'a-call-1'), isEmpty);
      });

      test('a call that is not ringing cannot be picked up', () async {
        await start((_) => const B2buaPickup('nobody'));
        aT.receive(
          _aLegInvite(body: carolOffer, contentType: 'application/sdp'),
        );
        await _pump();
        expect(aFinals().single.statusCode, 481);
      });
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

  group('B2bua call transfer', () {
    late _FakeTransport aT;
    late _FakeTransport bT;
    late B2bua b2bua;
    late List<B2buaCallEvent> events;
    final carolEp = Endpoint(
      address: InternetAddress('192.0.2.30'),
      port: 5060,
      protocol: TransportProtocol.udp,
    );
    const aliceSdp =
        'v=0\r\no=alice 1 1 IN IP4 192.0.2.10\r\ns=-\r\nc=IN IP4 192.0.2.10\r\n'
        't=0 0\r\nm=audio 4000 RTP/AVP 0\r\na=recvonly\r\n';
    const bobSdp =
        'v=0\r\no=bob 1 1 IN IP4 192.0.2.20\r\ns=-\r\nc=IN IP4 192.0.2.20\r\n'
        't=0 0\r\nm=audio 5000 RTP/AVP 0\r\n';
    const carolSdp =
        'v=0\r\no=carol 1 1 IN IP4 192.0.2.30\r\ns=-\r\nc=IN IP4 192.0.2.30\r\n'
        't=0 0\r\nm=audio 6000 RTP/AVP 0\r\n';
    B2buaTransferRequest? lastRefer;

    List<SipRequest> sentRequests(_FakeTransport t, String method) {
      final seen = <String>{};
      return t.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipRequest>()
          .where(
            (r) => r.method == method && seen.add(r.parseVias().first.branch!),
          )
          .toList();
    }

    List<SipResponse> sentResponses(_FakeTransport t, String method) => t.sent
        .map((m) => _parser.parse(m.bytes))
        .whereType<SipResponse>()
        .where((r) => r.parseCSeq().method == method)
        .toList();

    setUp(() async {
      aT = _FakeTransport(localEndpoint: _aLocalEp, defaultPeer: _aPeerEp);
      bT = _FakeTransport(localEndpoint: _bLocalEp, defaultPeer: _bPeerEp);
      events = [];
      lastRefer = null;
    });

    Future<void> startB2bua({B2buaJoinFn? onJoin}) async {
      b2bua = B2bua(
        aTransport: aT,
        bTransport: bT,
        aLocalContact: _aContact,
        bLocalContact: _bContact,
        routeInvite: (inbound) async {
          final req = inbound.message as SipRequest;
          if (req.callId == 'a-call-3') return const B2buaRetrieve('a-call-1');
          final toCarol = req.callId == 'a-call-2';
          return B2buaRoute(
            destination: toCarol ? carolEp : _bPeerEp,
            requestUri: SipUri.parse(
              toCarol ? 'sip:carol@192.0.2.30' : 'sip:bob@192.0.2.20',
            ),
            to: NameAddr.parse(
              toCarol ? '<sip:carol@b2bua.test>' : '<sip:bob@b2bua.test>',
            ),
          );
        },
        onRefer: (r) {
          lastRefer = r;
          if (r.referTo.uri.user == 'park') return const B2buaPark();
          return r.referTo.uri.user == 'nobody'
              ? const B2buaReject(404, 'Not Found')
              : B2buaRoute(
                  destination: carolEp,
                  requestUri: SipUri.parse('sip:carol@192.0.2.30'),
                  to: NameAddr.parse('<sip:carol@b2bua.test>'),
                );
        },
        onJoin: onJoin,
      );
      b2bua.callEvents.listen(events.add);
      await b2bua.start();
    }

    tearDown(() async {
      await b2bua.stop();
      await aT.close();
      await bT.close();
    });

    /// alice (A) calls bob (B), bob answers. Returns bob's INVITE and
    /// alice's 200.
    Future<(SipRequest, SipResponse)> call({B2buaJoinFn? onJoin}) async {
      await startB2bua(onJoin: onJoin);
      aT.receive(_aLegInvite(body: aliceSdp, contentType: 'application/sdp'));
      await _pump();
      final bInvite = sentRequests(bT, 'INVITE').single;
      bT.receive(
        _build200ForBLegInvite(
          bInvite,
          toTag: 'bob-tag',
          body: bobSdp,
          contentType: 'application/sdp',
        ),
      );
      await _pump();
      final aLeg200 = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .firstWhere((r) => r.statusCode == 200);
      return (bInvite, aLeg200);
    }

    void bobRefers(SipRequest bInvite, String referTo) => bT.receive(
      _bLegInDialogFromCallee(
        'REFER',
        bInvite,
        calleeTag: 'bob-tag',
        branch: 'z9hG4bK-refer-1',
        cseq: 5,
        extraHeaders: [MapEntry('Refer-To', referTo)],
      ),
    );

    /// Answers every NOTIFY the B2BUA sent on [t] so far.
    void ackNotifies(_FakeTransport t) {
      for (final n in sentRequests(t, 'NOTIFY')) {
        t.receive(_okFor(n));
      }
    }

    test('blind transfer: the callee REFERs, carol replaces bob', () async {
      final (bInvite, aLeg200) = await call();

      bobRefers(bInvite, '<sip:carol@b2bua.test>');
      await _pump();

      expect(sentResponses(bT, 'REFER').single.statusCode, 202);
      expect(lastRefer!.fromCaller, isFalse);
      expect(lastRefer!.aCallId, 'a-call-1');
      final trying = sentRequests(bT, 'NOTIFY').single;
      expect(utf8.decode(trying.bodyBytes()), 'SIP/2.0 100 Trying\r\n');
      expect(trying.firstHeader('event')!.value(), 'refer');
      ackNotifies(bT);

      final toCarol = sentRequests(bT, 'INVITE').last;
      expect(toCarol.requestUri, 'sip:carol@192.0.2.30');
      final offer = utf8.decode(toCarol.bodyBytes());
      expect(offer, contains('m=audio 4000'), reason: "alice's media");
      expect(offer, contains('a=sendrecv'), reason: 'taken off hold');
      expect(offer, isNot(contains('a=recvonly')));

      bT.receive(
        _build200ForBLegInvite(
          toCarol,
          toTag: 'carol-tag',
          contact: '<sip:carol@192.0.2.30:5060>',
          body: carolSdp,
          contentType: 'application/sdp',
        ),
        from: carolEp,
      );
      await _pump();
      final reInvite = sentRequests(aT, 'INVITE').single;
      expect(reInvite.callId, 'a-call-1');
      expect(utf8.decode(reInvite.bodyBytes()), carolSdp);
      aT.receive(_okFor(reInvite, body: aliceSdp));
      await _pump();

      final done = sentRequests(bT, 'NOTIFY').last;
      expect(utf8.decode(done.bodyBytes()), 'SIP/2.0 200 OK\r\n');
      expect(
        done.firstHeader('subscription-state')!.value(),
        startsWith('terminated'),
      );
      bT.receive(_okFor(done));
      await _pump();
      final bye = sentRequests(bT, 'BYE').single;
      expect(bye.callId, bInvite.callId, reason: 'bob is released');
      expect(
        events.whereType<B2buaCallTransferred>().single.callerReplaced,
        isFalse,
      );

      // alice's next BYE reaches carol.
      aT.receive(_aLegByeFor200(aLeg200, cseq: 9));
      await _pump();
      expect(sentRequests(bT, 'BYE').last.callId, toCarol.callId);
    });

    test('a failed transfer reports the status and keeps the call', () async {
      final (bInvite, aLeg200) = await call();
      bobRefers(bInvite, '<sip:carol@b2bua.test>');
      await _pump();
      ackNotifies(bT);
      final toCarol = sentRequests(bT, 'INVITE').last;

      bT.receive(
        _buildNonFinalForBLegInvite(toCarol, code: 486, reason: 'Busy Here'),
        from: carolEp,
      );
      await _pump();

      final failed = sentRequests(bT, 'NOTIFY').last;
      expect(utf8.decode(failed.bodyBytes()), 'SIP/2.0 486 Busy Here\r\n');
      expect(sentRequests(bT, 'BYE'), isEmpty);
      expect(events.whereType<B2buaCallTransferred>(), isEmpty);
      aT.receive(_aLegByeFor200(aLeg200, cseq: 9));
      await _pump();
      expect(
        sentRequests(bT, 'BYE').single.callId,
        bInvite.callId,
        reason: 'still bridged to bob',
      );
    });

    test('a refused target answers the REFER itself', () async {
      final (bInvite, _) = await call();

      bobRefers(bInvite, '<sip:nobody@b2bua.test>');
      await _pump();

      expect(sentResponses(bT, 'REFER').single.statusCode, 404);
      expect(sentRequests(bT, 'NOTIFY'), isEmpty);
    });

    test('the transferor may hang up before the target answers', () async {
      final (bInvite, _) = await call();
      bobRefers(bInvite, '<sip:carol@b2bua.test>');
      await _pump();
      ackNotifies(bT);
      final toCarol = sentRequests(bT, 'INVITE').last;

      bT.receive(_bLegByeFromCallee(bInvite, calleeTag: 'bob-tag', cseq: 6));
      await _pump();
      expect(sentRequests(aT, 'BYE'), isEmpty, reason: 'alice stays');
      expect(events.whereType<B2buaCallEnded>(), isEmpty);

      bT.receive(
        _build200ForBLegInvite(
          toCarol,
          toTag: 'carol-tag',
          contact: '<sip:carol@192.0.2.30:5060>',
          body: carolSdp,
          contentType: 'application/sdp',
        ),
        from: carolEp,
      );
      await _pump();
      aT.receive(_okFor(sentRequests(aT, 'INVITE').single, body: aliceSdp));
      await _pump();

      expect(events.whereType<B2buaCallTransferred>(), hasLength(1));
      expect(sentRequests(bT, 'BYE'), isEmpty, reason: 'bob already left');
    });

    /// bob's consultation call to carol (bob is call 2's A side), answered.
    /// Returns carol's INVITE and the B2BUA's tag on bob's dialog.
    Future<(SipRequest, String)> consultCarol() async {
      // bob calls carol (consultation): bob is the A side of call 2.
      aT.receive(
        _aLegInvite(
          callId: 'a-call-2',
          branch: 'z9hG4bK-a-2',
          from: '<sip:bob@b2bua.test>;tag=bob2',
          body: bobSdp,
          contentType: 'application/sdp',
        ),
        from: _bPeerEp,
      );
      await _pump();
      final toCarol = sentRequests(bT, 'INVITE').last;
      bT.receive(
        _build200ForBLegInvite(
          toCarol,
          toTag: 'carol-tag',
          contact: '<sip:carol@192.0.2.30:5060>',
          body: carolSdp,
          contentType: 'application/sdp',
        ),
        from: carolEp,
      );
      await _pump();
      final bob2Ok = aT.sent
          .map((m) => _parser.parse(m.bytes))
          .whereType<SipResponse>()
          .lastWhere((r) => r.statusCode == 200 && r.callId == 'a-call-2');
      final pbxTag = bob2Ok.parseTo().tag!;
      return (toCarol, pbxTag);
    }

    String replacesCall2(String pbxTag) =>
        '<sip:carol@b2bua.test?Replaces=a-call-2%3Bto-tag%3D$pbxTag'
        '%3Bfrom-tag%3Dbob2>';

    test(
      'attended transfer joins alice and carol, releases bob twice',
      () async {
        final (bInvite, aLeg200) = await call();
        final (toCarol, pbxTag) = await consultCarol();

        bobRefers(
          bInvite,
          '<sip:carol@b2bua.test?Replaces=a-call-2%3Bto-tag%3D$pbxTag'
          '%3Bfrom-tag%3Dbob2>',
        );
        await _pump();
        expect(sentResponses(bT, 'REFER').single.statusCode, 202);
        expect(lastRefer, isNull, reason: 'no routing needed');
        ackNotifies(bT);

        // carol first gets alice's media (off hold) ...
        final toCarolAgain = sentRequests(bT, 'INVITE').last;
        expect(toCarolAgain.callId, toCarol.callId);
        expect(utf8.decode(toCarolAgain.bodyBytes()), contains('m=audio 4000'));
        bT.receive(_okFor(toCarolAgain, body: carolSdp), from: carolEp);
        await _pump();
        // ... then alice gets carol's.
        final toAlice = sentRequests(aT, 'INVITE').single;
        expect(toAlice.callId, 'a-call-1');
        expect(utf8.decode(toAlice.bodyBytes()), carolSdp);
        aT.receive(_okFor(toAlice, body: aliceSdp));
        await _pump();
        final done = sentRequests(bT, 'NOTIFY').last;
        expect(utf8.decode(done.bodyBytes()), 'SIP/2.0 200 OK\r\n');
        bT.receive(_okFor(done));
        await _pump();

        expect(sentRequests(bT, 'BYE').single.callId, bInvite.callId);
        expect(sentRequests(aT, 'BYE').single.callId, 'a-call-2');
        expect(
          events.whereType<B2buaCallTransferred>().single.joinedCallId,
          'a-call-2',
        );
        expect(
          events.whereType<B2buaCallEnded>().single,
          isA<B2buaCallEnded>()
              .having((e) => e.aCallId, 'call', 'a-call-2')
              .having((e) => e.reason, 'reason', B2buaEndReason.transferred),
        );
        expect(b2bua.activeCallIds, ['a-call-1']);

        aT.receive(_aLegByeFor200(aLeg200, cseq: 9));
        await _pump();
        expect(sentRequests(bT, 'BYE').last.callId, toCarol.callId);
      },
    );

    test('onJoin decides who may join calls', () async {
      final joins = <B2buaJoinRequest>[];
      var allow = false;
      final (bInvite, _) = await call(
        onJoin: (r) {
          joins.add(r);
          return allow;
        },
      );
      final (_, pbxTag) = await consultCarol();

      bobRefers(bInvite, replacesCall2(pbxTag));
      await _pump();
      expect(sentResponses(bT, 'REFER').single.statusCode, 403);
      expect(joins.single.aCallId, 'a-call-1');
      expect(joins.single.fromCaller, isFalse);
      expect(joins.single.joinedCallId, 'a-call-2');
      expect(joins.single.joinedFromCaller, isTrue);

      allow = true;
      bT.receive(
        _bLegInDialogFromCallee(
          'REFER',
          bInvite,
          calleeTag: 'bob-tag',
          branch: 'z9hG4bK-refer-2',
          cseq: 6,
          extraHeaders: [MapEntry('Refer-To', replacesCall2(pbxTag))],
        ),
      );
      await _pump();
      expect(sentResponses(bT, 'REFER').last.statusCode, 202);
    });

    /// bob parks alice; returns alice's 200 (for her BYE later).
    Future<SipResponse> parkAlice() async {
      final (bInvite, aLeg200) = await call();
      bobRefers(bInvite, '<sip:park@b2bua.test>');
      await _pump();
      expect(sentResponses(bT, 'REFER').single.statusCode, 202);
      ackNotifies(bT);
      final hold = sentRequests(aT, 'INVITE').single;
      final body = utf8.decode(hold.bodyBytes());
      expect(body, contains('a=inactive'));
      expect(body, contains('m=audio 5000'), reason: "bob's SDP, inactive");
      aT.receive(
        _okFor(hold, body: aliceSdp.replaceAll('a=recvonly', 'a=inactive')),
      );
      await _pump();
      final done = sentRequests(bT, 'NOTIFY').last;
      expect(utf8.decode(done.bodyBytes()), 'SIP/2.0 200 OK\r\n');
      bT.receive(_okFor(done));
      await _pump();
      expect(sentRequests(bT, 'BYE').single.callId, bInvite.callId);
      expect(events.whereType<B2buaCallParked>().single.callerParked, isTrue);
      expect(b2bua.parkedCallIds, ['a-call-1']);
      expect(b2bua.activeCallIds, isEmpty);
      return aLeg200;
    }

    test('park holds the transferee alone; retrieve connects dave', () async {
      final aLeg200 = await parkAlice();
      const daveSdp =
          'v=0\r\no=dave 1 1 IN IP4 192.0.2.40\r\ns=-\r\nc=IN IP4 192.0.2.40\r\n'
          't=0 0\r\nm=audio 7000 RTP/AVP 0\r\n';
      final daveEp = Endpoint(
        address: InternetAddress('192.0.2.40'),
        port: 5060,
        protocol: TransportProtocol.udp,
      );
      aT.receive(
        _aLegInvite(
          callId: 'a-call-3',
          branch: 'z9hG4bK-a-3',
          from: '<sip:dave@b2bua.test>;tag=dave',
          body: daveSdp,
          contentType: 'application/sdp',
        ),
        from: daveEp,
      );
      await _pump();
      final toAlice = sentRequests(aT, 'INVITE').last;
      expect(toAlice.callId, 'a-call-1');
      expect(utf8.decode(toAlice.bodyBytes()), daveSdp);
      aT.receive(_okFor(toAlice, body: aliceSdp));
      await _pump();

      final daveOk = sentResponses(
        aT,
        'INVITE',
      ).where((r) => r.callId == 'a-call-3' && r.statusCode == 200).single;
      expect(utf8.decode(daveOk.bodyBytes()), aliceSdp);
      expect(
        events.whereType<B2buaCallTransferred>().single.retrieveCallId,
        'a-call-3',
      );
      expect(b2bua.parkedCallIds, isEmpty);

      aT.receive(_aLegByeFor200(aLeg200, cseq: 9));
      await _pump();
      final bye = sentRequests(aT, 'BYE').single;
      expect(bye.callId, 'a-call-3', reason: "alice's BYE reaches dave");
    });

    test('a parked party can hang up, but not re-offer', () async {
      final aLeg200 = await parkAlice();
      aT.receive(
        _aLegInDialogFor200(
          'INVITE',
          aLeg200,
          branch: 'z9hG4bK-a-reinv',
          cseq: 8,
          body: aliceSdp,
          contentType: 'application/sdp',
        ),
      );
      await _pump();
      expect(sentResponses(aT, 'INVITE').last.statusCode, 488);

      aT.receive(_aLegByeFor200(aLeg200, cseq: 9));
      await _pump();
      expect(sentResponses(aT, 'BYE').single.statusCode, 200);
      expect(
        events.whereType<B2buaCallEnded>().single.reason,
        B2buaEndReason.callerHangup,
      );
      expect(b2bua.parkedCallIds, isEmpty);
    });

    test('ringBack connects whoever answers to the parked party', () async {
      await parkAlice();
      final result = b2bua.ringBack(
        'a-call-1',
        B2buaRoute(
          destination: carolEp,
          requestUri: SipUri.parse('sip:carol@192.0.2.30'),
          to: NameAddr.parse('<sip:carol@b2bua.test>'),
        ),
      );
      await _pump();
      final toCarol = sentRequests(bT, 'INVITE').last;
      final offer = utf8.decode(toCarol.bodyBytes());
      expect(offer, contains('m=audio 4000'), reason: "alice's media");
      expect(offer, contains('a=sendrecv'));
      expect(b2bua.parkedCallIds, ['a-call-1'], reason: 'still parked');
      bT.receive(
        _build200ForBLegInvite(
          toCarol,
          toTag: 'carol-tag',
          contact: '<sip:carol@192.0.2.30:5060>',
          body: carolSdp,
          contentType: 'application/sdp',
        ),
        from: carolEp,
      );
      await _pump();
      final reInvite = sentRequests(aT, 'INVITE').last;
      expect(utf8.decode(reInvite.bodyBytes()), carolSdp);
      aT.receive(_okFor(reInvite, body: aliceSdp));

      expect(await result, isTrue);
      expect(b2bua.parkedCallIds, isEmpty);
      expect(b2bua.activeCallIds, ['a-call-1']);
      expect(events.whereType<B2buaCallTransferred>().single.target, isNotNull);
    });

    group('redirect and park by the PBX (U-044)', () {
      B2buaRoute carol() => B2buaRoute(
        destination: carolEp,
        requestUri: SipUri.parse('sip:carol@192.0.2.30'),
        to: NameAddr.parse('<sip:carol@b2bua.test>'),
      );

      test('redirect: alice stays and talks to carol; bob is released '
          'without NOTIFYs', () async {
        final (bInvite, aLeg200) = await call();
        final done = b2bua.redirect(
          'a-call-1',
          callerStays: true,
          route: carol(),
        );
        await _pump();
        final toCarol = sentRequests(bT, 'INVITE').last;
        expect(toCarol.requestUri, 'sip:carol@192.0.2.30');
        expect(utf8.decode(toCarol.bodyBytes()), contains('m=audio 4000'));
        bT.receive(
          _build200ForBLegInvite(
            toCarol,
            toTag: 'carol-tag',
            contact: '<sip:carol@192.0.2.30:5060>',
            body: carolSdp,
            contentType: 'application/sdp',
          ),
          from: carolEp,
        );
        await _pump();
        final reInvite = sentRequests(aT, 'INVITE').single;
        expect(utf8.decode(reInvite.bodyBytes()), carolSdp);
        aT.receive(_okFor(reInvite, body: aliceSdp));
        await _pump();

        expect(await done, isTrue);
        expect(sentRequests(bT, 'NOTIFY'), isEmpty);
        expect(sentRequests(bT, 'BYE').single.callId, bInvite.callId);
        expect(
          events.whereType<B2buaCallTransferred>().single.callerReplaced,
          isFalse,
        );
        aT.receive(_aLegByeFor200(aLeg200, cseq: 9));
        await _pump();
        expect(sentRequests(bT, 'BYE').last.callId, toCarol.callId);
      });

      test('a failed redirect keeps the call', () async {
        final (bInvite, aLeg200) = await call();
        final done = b2bua.redirect(
          'a-call-1',
          callerStays: true,
          route: carol(),
        );
        await _pump();
        bT.receive(
          _buildNonFinalForBLegInvite(
            sentRequests(bT, 'INVITE').last,
            code: 486,
            reason: 'Busy Here',
          ),
          from: carolEp,
        );
        await _pump();
        expect(await done, isFalse);
        expect(sentRequests(bT, 'BYE'), isEmpty);
        expect(sentRequests(bT, 'NOTIFY'), isEmpty);
        aT.receive(_aLegByeFor200(aLeg200, cseq: 9));
        await _pump();
        expect(sentRequests(bT, 'BYE').single.callId, bInvite.callId);
      });

      test('redirect refuses unknown calls, rejects and a second one',
          () async {
        await call();
        expect(
          await b2bua.redirect('nope', callerStays: true, route: carol()),
          isFalse,
        );
        expect(
          await b2bua.redirect(
            'a-call-1',
            callerStays: true,
            route: const B2buaReject(404, 'Not Found'),
          ),
          isFalse,
        );
        unawaited(
          b2bua.redirect('a-call-1', callerStays: true, route: carol()),
        );
        await _pump();
        expect(
          await b2bua.redirect('a-call-1', callerStays: false, route: carol()),
          isFalse,
          reason: 'one transfer at a time',
        );
      });

      test('park: alice waits alone, bob released without NOTIFYs',
          () async {
        final (bInvite, _) = await call();
        final done = b2bua.park('a-call-1', parkCaller: true);
        await _pump();
        final hold = sentRequests(aT, 'INVITE').single;
        expect(utf8.decode(hold.bodyBytes()), contains('a=inactive'));
        aT.receive(
          _okFor(hold, body: aliceSdp.replaceAll('a=recvonly', 'a=inactive')),
        );
        await _pump();
        expect(await done, isTrue);
        expect(sentRequests(bT, 'NOTIFY'), isEmpty);
        expect(sentRequests(bT, 'BYE').single.callId, bInvite.callId);
        expect(events.whereType<B2buaCallParked>().single.callerParked, isTrue);
        expect(b2bua.parkedCallIds, ['a-call-1']);
        expect(await b2bua.park('a-call-1', parkCaller: true), isFalse,
            reason: 'not bridged any more');
      });
    });

    group('originate (RFC 3725 flow I)', () {
      B2buaRoute bob() => B2buaRoute(
        destination: _bPeerEp,
        requestUri: SipUri.parse('sip:bob@192.0.2.20'),
        to: NameAddr.parse('<sip:bob@b2bua.test>'),
      );
      B2buaRoute carol() => B2buaRoute(
        destination: carolEp,
        requestUri: SipUri.parse('sip:carol@192.0.2.30'),
        to: NameAddr.parse('<sip:carol@b2bua.test>'),
      );

      /// Starts an originate, bob answers with his offer; returns the call
      /// and bob's INVITE.
      Future<(B2buaOrigination, SipRequest)> bobAnswers({
        B2buaRouteResult? second,
      }) async {
        await startB2bua();
        final call = b2bua.originate(
          first: bob(),
          then: (answered) {
            expect(answered?.requestUri.user, 'bob');
            return second ?? carol();
          },
        );
        await _pump();
        expect(b2bua.pendingCallIds, [call.aCallId]);
        final toBob = sentRequests(bT, 'INVITE').single;
        expect(toBob.callId, call.aCallId);
        expect(toBob.bodyBytes(), isEmpty, reason: 'no offer: bob makes it');
        bT.receive(
          _build200ForBLegInvite(
            toBob,
            toTag: 'bob-tag',
            body: bobSdp,
            contentType: 'application/sdp',
          ),
        );
        await _pump();
        expect(
          events.whereType<B2buaOriginatorAnswered>().single.aCallId,
          call.aCallId,
        );
        return (call, toBob);
      }

      List<SipRequest> acksTo(SipRequest invite) => [
        for (final r in sentRequests(bT, 'ACK'))
          if (r.callId == invite.callId) r,
      ];

      test('bob answers, carol gets his offer, bob her answer', () async {
        final (call, toBob) = await bobAnswers();
        final toCarol = sentRequests(bT, 'INVITE').last;
        expect(toCarol.requestUri, 'sip:carol@192.0.2.30');
        expect(utf8.decode(toCarol.bodyBytes()), bobSdp);
        expect(acksTo(toBob), isEmpty, reason: 'ACK waits for the answer');

        bT.receive(
          _build200ForBLegInvite(
            toCarol,
            toTag: 'carol-tag',
            contact: '<sip:carol@192.0.2.30:5060>',
            body: carolSdp,
            contentType: 'application/sdp',
          ),
          from: carolEp,
        );
        await _pump();
        expect(await call.connected, isTrue);
        final ack = acksTo(toBob).single;
        expect(utf8.decode(ack.bodyBytes()), carolSdp);
        expect(ack.firstHeader('content-type')!.value(), 'application/sdp');
        expect(acksTo(toCarol), hasLength(1));
        expect(b2bua.activeCallIds, [call.aCallId]);
        expect(b2bua.pendingCallIds, isEmpty);
        expect(events.whereType<B2buaCallAnswered>().single.target, isNotNull);

        // bob hangs up: carol gets the BYE.
        bT.receive(
          _bLegInDialogFromCallee(
            'BYE',
            toBob,
            calleeTag: 'bob-tag',
            branch: 'z9hG4bK-bob-bye',
            cseq: 2,
          ),
        );
        await _pump();
        expect(sentRequests(bT, 'BYE').single.callId, toCarol.callId);
        expect(
          events.whereType<B2buaCallEnded>().single.reason,
          B2buaEndReason.callerHangup,
        );
      });

      test('carol busy: bob gets an ACK refusing his offer, then BYE',
          () async {
        final (call, toBob) = await bobAnswers();
        final toCarol = sentRequests(bT, 'INVITE').last;
        bT.receive(
          _buildNonFinalForBLegInvite(
            toCarol,
            code: 486,
            reason: 'Busy Here',
            toTag: 'carol-tag',
          ),
          from: carolEp,
        );
        await _pump();
        expect(await call.connected, isFalse);
        final refusal = utf8.decode(acksTo(toBob).single.bodyBytes());
        expect(refusal, contains('m=audio 0 RTP/AVP 0'));
        expect(sentRequests(bT, 'BYE').single.callId, toBob.callId);
        final ended = events.whereType<B2buaCallEnded>().single;
        expect(ended.reason, B2buaEndReason.rejected);
        expect(ended.statusCode, 486);
        expect(b2bua.activeCallIds, isEmpty);
      });

      test('a refused second target ends the call with its status',
          () async {
        final (call, toBob) = await bobAnswers(
          second: const B2buaReject(403, 'Forbidden'),
        );
        expect(await call.connected, isFalse);
        expect(acksTo(toBob), hasLength(1));
        expect(sentRequests(bT, 'BYE').single.callId, toBob.callId);
        expect(events.whereType<B2buaCallEnded>().single.statusCode, 403);
      });

      test('cancelPending while the first party rings', () async {
        await startB2bua();
        final call = b2bua.originate(first: bob(), then: (_) => carol());
        await _pump();
        final toBob = sentRequests(bT, 'INVITE').single;
        expect(await b2bua.cancelPending(call.aCallId), isTrue);
        await _pump();
        expect(sentRequests(bT, 'CANCEL').single.callId, toBob.callId);
        bT.receive(
          _buildNonFinalForBLegInvite(
            toBob,
            code: 487,
            reason: 'Request Terminated',
            toTag: 'bob-tag',
          ),
        );
        await _pump();
        expect(await call.connected, isFalse);
        expect(
          events.whereType<B2buaCallEnded>().single.reason,
          B2buaEndReason.cancelled,
        );
        expect(sentRequests(bT, 'INVITE'), hasLength(1), reason: 'no carol');
      });
    });

    test('Replaces naming someone else\'s call is refused', () async {
      final (bInvite, _) = await call();

      bobRefers(
        bInvite,
        '<sip:carol@b2bua.test?Replaces=a-call-1%3Bto-tag%3Dx%3Bfrom-tag%3Dalice>',
      );
      await _pump();

      expect(sentResponses(bT, 'REFER').single.statusCode, 481);
    });
  });
}
