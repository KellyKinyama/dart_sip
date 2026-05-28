// End-to-end loopback integration test for [B2bua] running over
// real `WsSipTransport`s. Same shape as the TCP / TLS loopback
// tests (Phases 30 / 33) — caller and callee each hold a raw WS
// SIP transport; the B2BUA sits in between with its own A-side
// and B-side WS transports. Exercises the full INVITE / 200 /
// ACK / BYE / 200 flow end-to-end so any breakage in WS framing,
// handshake, bridging, or transaction wiring lights up one signal.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

Future<WsSipTransport> _bindWs() async {
  final t = WsSipTransport(
    bindAddress: InternetAddress.loopbackIPv4,
    bindPort: 0,
  );
  await t.start();
  return t;
}

String _buildOkLike({
  required SipRequest req,
  required int status,
  required String reason,
  String? toTag,
  String? contact,
}) {
  final viaLines = StringBuffer();
  for (final h in req.headersOf('via')) {
    viaLines.write('Via: ${h.value()}\r\n');
  }
  final to = req.parseTo();
  final toLine = toTag == null
      ? req.firstHeader('to')!.value()
      : '<${to.uri}>;tag=$toTag';
  final sb = StringBuffer()
    ..write('SIP/2.0 $status $reason\r\n')
    ..write(viaLines.toString())
    ..write('From: ${req.firstHeader('from')!.value()}\r\n')
    ..write('To: $toLine\r\n')
    ..write('Call-ID: ${req.callId}\r\n')
    ..write('CSeq: ${req.firstHeader('cseq')!.value()}\r\n');
  if (contact != null) sb.write('Contact: $contact\r\n');
  sb.write('Content-Length: 0\r\n\r\n');
  return sb.toString();
}

void main() {
  group('B2bua — WS loopback integration', () {
    test('INVITE / 200 / ACK / BYE end-to-end through B2BUA over WS',
        () async {
      final callerT = await _bindWs();
      final aT = await _bindWs();
      final bT = await _bindWs();
      final calleeT = await _bindWs();

      addTearDown(() async {
        await callerT.close();
        await aT.close();
        await bT.close();
        await calleeT.close();
      });

      final aContact =
          NameAddr.parse('<sip:b2bua@127.0.0.1:${aT.localEndpoint.port}'
              ';transport=ws>');
      final bContact =
          NameAddr.parse('<sip:b2bua@127.0.0.1:${bT.localEndpoint.port}'
              ';transport=ws>');

      final b2bua = B2bua(
        aTransport: aT,
        bTransport: bT,
        aLocalContact: aContact,
        bLocalContact: bContact,
        routeInvite: (_) => B2buaRoute(
          destination: calleeT.localEndpoint,
          requestUri: SipUri.parse(
            'sip:callee@127.0.0.1:${calleeT.localEndpoint.port}'
            ';transport=ws',
          ),
          to: NameAddr.parse(
            '<sip:callee@127.0.0.1:${calleeT.localEndpoint.port}>',
          ),
        ),
      );
      await b2bua.start();
      addTearDown(b2bua.stop);

      // ---- callee: raw responder ----
      String? calleeToTag;
      final calleeByeOk = Completer<void>();
      calleeT.incoming.listen((m) async {
        final req = m.message as SipRequest;
        switch (req.method) {
          case 'INVITE':
            calleeToTag = 'callee-ws-tag-1';
            await calleeT.send(
              utf8.encode(_buildOkLike(
                req: req,
                status: 200,
                reason: 'OK',
                toTag: calleeToTag,
                contact:
                    '<sip:callee@127.0.0.1:${calleeT.localEndpoint.port}'
                    ';transport=ws>',
              )),
              m.source,
            );
          case 'ACK':
            break;
          case 'BYE':
            await calleeT.send(
              utf8.encode(_buildOkLike(
                req: req,
                status: 200,
                reason: 'OK',
              )),
              m.source,
            );
            calleeByeOk.complete();
        }
      });

      // ---- caller: raw INVITE issuer ----
      final callerCallId = 'ws-loop-${DateTime.now().microsecondsSinceEpoch}';
      const callerInviteBranch = 'z9hG4bKwsloop-1';
      final callerInvite =
          'INVITE sip:b2bua@127.0.0.1:${aT.localEndpoint.port};transport=ws'
          ' SIP/2.0\r\n'
          'Via: SIP/2.0/WS 127.0.0.1:${callerT.localEndpoint.port}'
          ';branch=$callerInviteBranch\r\n'
          'Max-Forwards: 70\r\n'
          'From: "Alice" <sip:alice@atlanta.example>;tag=alice-ws-tag\r\n'
          'To: "Bob" <sip:bob@b2bua.test>\r\n'
          'Call-ID: $callerCallId\r\n'
          'CSeq: 1 INVITE\r\n'
          'Contact: <sip:alice@127.0.0.1:${callerT.localEndpoint.port}'
          ';transport=ws>\r\n'
          'Content-Length: 0\r\n\r\n';

      final callerResponses = <SipResponse>[];
      final got200 = Completer<SipResponse>();
      final callerByeResp = Completer<SipResponse>();
      callerT.incoming.listen((m) {
        final msg = m.message;
        if (msg is! SipResponse) return;
        callerResponses.add(msg);
        final cseq = msg.parseCSeq();
        if (cseq.method == 'INVITE' &&
            msg.statusCode == 200 &&
            !got200.isCompleted) {
          got200.complete(msg);
        }
        if (cseq.method == 'BYE' &&
            msg.statusCode >= 200 &&
            !callerByeResp.isCompleted) {
          callerByeResp.complete(msg);
        }
      });

      await callerT.send(
        Uint8List.fromList(utf8.encode(callerInvite)),
        aT.localEndpoint,
      );

      final ok = await got200.future.timeout(const Duration(seconds: 5));
      expect(ok.statusCode, 200);
      final callerSideToTag = ok.parseTo().tag;
      expect(callerSideToTag, isNotNull);
      expect(callerSideToTag, isNot(calleeToTag));

      // ACK the 2xx end-to-end on the caller leg.
      const ackBranch = 'z9hG4bKwsloop-ack-1';
      final ack =
          'ACK sip:b2bua@127.0.0.1:${aT.localEndpoint.port};transport=ws'
          ' SIP/2.0\r\n'
          'Via: SIP/2.0/WS 127.0.0.1:${callerT.localEndpoint.port}'
          ';branch=$ackBranch\r\n'
          'Max-Forwards: 70\r\n'
          'From: "Alice" <sip:alice@atlanta.example>;tag=alice-ws-tag\r\n'
          'To: "Bob" <sip:bob@b2bua.test>;tag=$callerSideToTag\r\n'
          'Call-ID: $callerCallId\r\n'
          'CSeq: 1 ACK\r\n'
          'Content-Length: 0\r\n\r\n';
      await callerT.send(utf8.encode(ack), aT.localEndpoint);

      await Future<void>.delayed(const Duration(milliseconds: 100));

      const byeBranch = 'z9hG4bKwsloop-bye-1';
      final bye =
          'BYE sip:b2bua@127.0.0.1:${aT.localEndpoint.port};transport=ws'
          ' SIP/2.0\r\n'
          'Via: SIP/2.0/WS 127.0.0.1:${callerT.localEndpoint.port}'
          ';branch=$byeBranch\r\n'
          'Max-Forwards: 70\r\n'
          'From: "Alice" <sip:alice@atlanta.example>;tag=alice-ws-tag\r\n'
          'To: "Bob" <sip:bob@b2bua.test>;tag=$callerSideToTag\r\n'
          'Call-ID: $callerCallId\r\n'
          'CSeq: 2 BYE\r\n'
          'Content-Length: 0\r\n\r\n';
      await callerT.send(utf8.encode(bye), aT.localEndpoint);

      final byeResp = await callerByeResp.future
          .timeout(const Duration(seconds: 5));
      expect(byeResp.statusCode, 200);

      await calleeByeOk.future.timeout(const Duration(seconds: 5));
    });
  });
}
