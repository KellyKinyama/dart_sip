import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uac/sip_uac.dart';
import 'package:test/test.dart';

const _parser = SipParser();

final _localEp = Endpoint(
  address: InternetAddress.loopbackIPv4,
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _peerEp = Endpoint(
  address: InternetAddress('192.0.2.20'),
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _localContact =
    NameAddr.parse('<sip:uac@127.0.0.1:5060;transport=udp>');

class _FakeTransport implements SipTransport {
  final _incoming = StreamController<InboundSipMessage>.broadcast();
  final _events = StreamController<TransportEvent>.broadcast();
  final List<({Uint8List bytes, Endpoint dest})> sent = [];

  @override
  Endpoint get localEndpoint => _localEp;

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

  void receive(String wire, {Endpoint? from}) {
    final msg = _parser.parse(Uint8List.fromList(utf8.encode(wire)));
    _incoming.add(InboundSipMessage(
      message: msg,
      source: from ?? _peerEp,
      local: _localEp,
      receivedAt: DateTime.now(),
    ));
  }
}

SipRequest _parseRequest(Uint8List bytes) =>
    _parser.parse(bytes) as SipRequest;

OutboundRequest _options() => OutboundRequest(
      method: 'OPTIONS',
      requestUri: SipUri.parse('sip:bob@example.com'),
      from: NameAddr.parse('<sip:alice@example.com>'),
      to: NameAddr.parse('<sip:bob@example.com>'),
    );

OutboundRequest _invite() => OutboundRequest(
      method: 'INVITE',
      requestUri: SipUri.parse('sip:bob@example.com'),
      from: NameAddr.parse('<sip:alice@atlanta.example>'),
      to: NameAddr.parse('<sip:bob@example.com>'),
    );

/// Build a response that echoes the Via / From / Call-ID / CSeq of
/// the request bytes the runner just sent.
String _response({
  required Uint8List forRequest,
  required int status,
  required String reason,
  String? toTag,
  String? contact,
  Iterable<String> recordRoute = const [],
}) {
  final req = _parseRequest(forRequest);
  final via = req.firstHeader('via')!.value();
  final from = req.firstHeader('from')!.value();
  final callId = req.callId!;
  final cseq = req.parseCSeq();
  final to = req.parseTo();
  final toLine = toTag == null
      ? req.firstHeader('to')!.value()
      : '${_renderAddr(to)};tag=$toTag';

  final sb = StringBuffer()
    ..write('SIP/2.0 $status $reason\r\n')
    ..write('Via: $via\r\n');
  for (final rr in recordRoute) {
    sb.write('Record-Route: $rr\r\n');
  }
  sb
    ..write('From: $from\r\n')
    ..write('To: $toLine\r\n')
    ..write('Call-ID: $callId\r\n')
    ..write('CSeq: ${cseq.sequence} ${cseq.method}\r\n');
  if (contact != null) {
    sb.write('Contact: $contact\r\n');
  }
  sb.write('Content-Length: 0\r\n\r\n');
  return sb.toString();
}

String _renderAddr(NameAddr a) {
  if (a.hasAngleBrackets || a.displayName != null) {
    final disp = a.displayName != null ? '"${a.displayName}" ' : '';
    return '$disp<${a.uri}>';
  }
  return a.uri.toString();
}

void main() {
  group('UacRunner — out-of-dialog', () {
    test('OPTIONS round-trip: handle completes on first ≥ 200', () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact)
        ..start();

      final handle = await runner.send(_options(), _peerEp);
      expect(t.sent, hasLength(1));
      expect(handle.method, 'OPTIONS');

      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 200,
        reason: 'OK',
      ));

      final rsp = await handle.finalResponse.timeout(
        const Duration(seconds: 1),
      );
      expect(rsp.statusCode, 200);
      expect(runner.pendingCount, 0);
      await runner.stop();
      await t.close();
    });

    test('non-INVITE 404: completes with no auto-ACK', () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact)
        ..start();

      final handle = await runner.send(_options(), _peerEp);
      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 404,
        reason: 'Not Found',
        toTag: 'srv',
      ));

      final rsp = await handle.finalResponse;
      expect(rsp.statusCode, 404);
      // Only the original OPTIONS was sent.
      expect(t.sent, hasLength(1));
      await runner.stop();
      await t.close();
    });

    test('runner mints branch / Call-ID / From-tag when absent', () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact)
        ..start();

      final handle = await runner.send(_options(), _peerEp);
      final req = _parseRequest(handle.requestBytes);

      final vias = req.parseVias();
      expect(vias.single.branch, startsWith('z9hG4bK'));
      expect(req.callId, isNotEmpty);
      expect(req.parseFrom().tag, isNotNull);
      expect(req.parseTo().tag, isNull);
      await runner.stop();
      await t.close();
    });

    test('caller-supplied Call-ID and From-tag are preserved', () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact)
        ..start();

      final req = OutboundRequest(
        method: 'OPTIONS',
        requestUri: SipUri.parse('sip:bob@example.com'),
        from: NameAddr.parse('<sip:alice@example.com>;tag=fixed-from'),
        to: NameAddr.parse('<sip:bob@example.com>'),
        callId: 'fixed-call-id@dart-sip',
      );
      final handle = await runner.send(req, _peerEp);
      final parsed = _parseRequest(handle.requestBytes);
      expect(parsed.callId, 'fixed-call-id@dart-sip');
      expect(parsed.parseFrom().tag, 'fixed-from');
      await runner.stop();
      await t.close();
    });

    test('responses with unknown branch are dropped', () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact)
        ..start();

      final handle = await runner.send(_options(), _peerEp);
      // Fabricate a response for a different branch.
      t.receive('SIP/2.0 200 OK\r\n'
          'Via: SIP/2.0/UDP 127.0.0.1:5060;branch=z9hG4bK-unknown\r\n'
          'From: <sip:x@y>;tag=a\r\n'
          'To: <sip:x@y>;tag=b\r\n'
          'Call-ID: ghost\r\n'
          'CSeq: 1 OPTIONS\r\n'
          'Content-Length: 0\r\n\r\n');
      // No completion expected.
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(handle.finalResponse.toString(), contains('Future'));
      expect(runner.pendingCount, 1);
      await runner.stop();
      await t.close();
    });
  });

  group('UacRunner — INVITE', () {
    test('1xx-with-tag → 2xx: early dialog confirmed; ack() succeeds',
        () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact)
        ..start();
      final handle = await runner.invite(_invite(), _peerEp);

      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 180,
        reason: 'Ringing',
        toTag: 'srv-early',
        contact: '<sip:bob@192.0.2.20:5060>',
      ));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(handle.dialog, isNotNull);
      expect(handle.dialog!.state, DialogState.early);

      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 200,
        reason: 'OK',
        toTag: 'srv-early',
        contact: '<sip:bob@192.0.2.20:5060>',
      ));
      final rsp = await handle.finalResponse;
      expect(rsp.statusCode, 200);
      expect(handle.dialog!.state, DialogState.confirmed);
      expect(runner.dialogStore.all, hasLength(1));

      final beforeAck = t.sent.length;
      await handle.ack();
      expect(t.sent, hasLength(beforeAck + 1));
      final ack = _parseRequest(t.sent.last.bytes);
      expect(ack.method, 'ACK');
      // End-to-end ACK MUST use a fresh branch (RFC 3261 §13.2.2.4).
      final ackBranch = ack.parseVias().single.branch;
      expect(ackBranch, isNot(handle.branch));
      // Same CSeq number as INVITE.
      expect(ack.parseCSeq().sequence, _parseRequest(handle.requestBytes).parseCSeq().sequence);
      await runner.stop();
      await t.close();
    });

    test('direct 2xx (no 1xx): dialog created + confirmed in one step',
        () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact)
        ..start();
      final handle = await runner.invite(_invite(), _peerEp);

      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 200,
        reason: 'OK',
        toTag: 'srv',
        contact: '<sip:bob@192.0.2.20:5060>',
      ));
      final rsp = await handle.finalResponse;
      expect(rsp.statusCode, 200);
      expect(handle.dialog, isNotNull);
      expect(handle.dialog!.state, DialogState.confirmed);
      await runner.stop();
      await t.close();
    });

    test('non-2xx final triggers in-transaction auto-ACK (same branch)',
        () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact)
        ..start();
      final handle = await runner.invite(_invite(), _peerEp);
      final inviteBranch = handle.branch;

      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 486,
        reason: 'Busy Here',
        toTag: 'srv',
      ));
      final rsp = await handle.finalResponse;
      expect(rsp.statusCode, 486);

      // Two outbound: INVITE + auto-ACK.
      expect(t.sent, hasLength(2));
      final ack = _parseRequest(t.sent.last.bytes);
      expect(ack.method, 'ACK');
      // §17.1.1.3: in-transaction ACK shares the INVITE's top-Via branch.
      expect(ack.parseVias().single.branch, inviteBranch);
      // And the To carries the server's tag.
      expect(ack.parseTo().tag, 'srv');
      // No dialog stored for a failed INVITE.
      expect(runner.dialogStore.all, isEmpty);
      await runner.stop();
      await t.close();
    });

    test('cancel(): reuses INVITE branch + CSeq, strips To-tag', () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact)
        ..start();
      final handle = await runner.invite(_invite(), _peerEp);
      // Receive a provisional so CANCEL is meaningful.
      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 180,
        reason: 'Ringing',
        toTag: 'srv',
        contact: '<sip:bob@192.0.2.20:5060>',
      ));
      await Future<void>.delayed(const Duration(milliseconds: 5));

      await handle.cancel();
      final cancel = _parseRequest(t.sent.last.bytes);
      expect(cancel.method, 'CANCEL');
      expect(cancel.parseVias().single.branch, handle.branch);
      final inviteReq = _parseRequest(handle.requestBytes);
      expect(cancel.parseCSeq().sequence, inviteReq.parseCSeq().sequence);
      expect(cancel.parseCSeq().method, 'CANCEL');
      // §9.1: CANCEL's To MUST NOT carry a tag, even if responses did.
      expect(cancel.parseTo().tag, isNull);
      await runner.stop();
      await t.close();
    });

    test('ack() before any dialog response throws StateError', () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact)
        ..start();
      final handle = await runner.invite(_invite(), _peerEp);
      await expectLater(handle.ack(), throwsA(isA<StateError>()));
      await runner.stop();
      await t.close();
    });

    test('concurrent INVITE + OPTIONS distinguished by branch', () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact)
        ..start();
      final inv = await runner.invite(_invite(), _peerEp);
      final opt = await runner.send(_options(), _peerEp);

      // Reply to OPTIONS first.
      t.receive(_response(
        forRequest: opt.requestBytes,
        status: 200,
        reason: 'OK',
      ));
      expect((await opt.finalResponse).statusCode, 200);
      // INVITE still pending.
      expect(runner.pendingCount, 1);

      t.receive(_response(
        forRequest: inv.requestBytes,
        status: 200,
        reason: 'OK',
        toTag: 'srv',
        contact: '<sip:bob@192.0.2.20:5060>',
      ));
      expect((await inv.finalResponse).statusCode, 200);
      expect(runner.pendingCount, 0);
      await runner.stop();
      await t.close();
    });

    test('invite() rejects non-INVITE method', () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact);
      expect(
        () => runner.invite(_options(), _peerEp),
        throwsA(isA<ArgumentError>()),
      );
      await t.close();
    });

    test('Record-Route on 2xx populates the dialog route set', () async {
      final t = _FakeTransport();
      final runner = UacRunner(transport: t, localContact: _localContact)
        ..start();
      final handle = await runner.invite(_invite(), _peerEp);

      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 200,
        reason: 'OK',
        toTag: 'srv',
        contact: '<sip:bob@192.0.2.20:5060>',
        recordRoute: const [
          '<sip:p1.example.com;lr>',
          '<sip:p2.example.com;lr>',
        ],
      ));
      await handle.finalResponse;
      expect(handle.dialog!.routeSet, hasLength(2));
      // §12.1.2: UAC reverses Record-Route order to form the route set.
      expect(handle.dialog!.routeSet.first.uri.host, 'p2.example.com');
      expect(handle.dialog!.routeSet.last.uri.host, 'p1.example.com');
      await runner.stop();
      await t.close();
    });
  });
}
