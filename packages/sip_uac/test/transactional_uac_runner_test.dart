import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uac/sip_uac.dart';
import 'package:test/test.dart';

import '../../sip_transaction/test/fake_scheduler.dart';

const _parser = SipParser();

final _localEp = Endpoint(
  address: InternetAddress.loopbackIPv4,
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _peerEp = Endpoint(
  address: InternetAddress('192.0.2.30'),
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _localContact =
    NameAddr.parse('<sip:uac@127.0.0.1:5060;transport=udp>');

class _FakeTransport implements SipTransport {
  final _incoming = StreamController<InboundSipMessage>.broadcast();
  final _events = StreamController<TransportEvent>.broadcast();
  final List<({Uint8List bytes, Endpoint dest})> sent = [];
  bool failNextSend = false;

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
    if (failNextSend) {
      failNextSend = false;
      throw const SocketException('simulated send failure');
    }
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

String _response({
  required Uint8List forRequest,
  required int status,
  required String reason,
  String? toTag,
  String? contact,
}) {
  final req = _parseRequest(forRequest);
  final via = req.firstHeader('via')!.value();
  final from = req.firstHeader('from')!.value();
  final callId = req.callId!;
  final cseq = req.parseCSeq();
  final to = req.parseTo();
  final toLine = toTag == null
      ? req.firstHeader('to')!.value()
      : '${to.hasAngleBrackets || to.displayName != null ? '<${to.uri}>' : '${to.uri}'};tag=$toTag';

  final sb = StringBuffer()
    ..write('SIP/2.0 $status $reason\r\n')
    ..write('Via: $via\r\n')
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

// Reasonable SipTimers for tests: short, deterministic.
const _testTimers = SipTimers(
  t1: Duration(milliseconds: 500),
  t2: Duration(seconds: 4),
);

void main() {
  group('TransactionalUacRunner — non-INVITE', () {
    test('OPTIONS round-trip completes with 200', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final runner = TransactionalUacRunner(
        transport: t,
        localContact: _localContact,
        scheduler: sched,
        timers: _testTimers,
      )..start();

      final handle = await runner.send(_options(), _peerEp);
      expect(t.sent, hasLength(1));

      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 200,
        reason: 'OK',
      ));

      final rsp = await handle.finalResponse.timeout(
        const Duration(seconds: 1),
      );
      expect(rsp.statusCode, 200);
      sched.drain();
      expect(runner.pendingCount, 0);
      await runner.stop();
      await t.close();
    });

    test('Timer F timeout surfaces UacTransactionTimeoutException',
        () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final runner = TransactionalUacRunner(
        transport: t,
        localContact: _localContact,
        scheduler: sched,
        timers: _testTimers,
      )..start();

      final handle = await runner.send(_options(), _peerEp);
      // No response: advance past 64*T1 → Timer F fires.
      sched.advance(_testTimers.sixtyFourT1 + const Duration(milliseconds: 1));
      await expectLater(
        handle.finalResponse,
        throwsA(isA<UacTransactionTimeoutException>()),
      );
      sched.drain();
      await runner.stop();
      await t.close();
    });

    test('Timer E retransmits until response arrives', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final runner = TransactionalUacRunner(
        transport: t,
        localContact: _localContact,
        scheduler: sched,
        timers: _testTimers,
      )..start();

      final handle = await runner.send(_options(), _peerEp);
      expect(t.sent.length, 1);
      // First retransmit at T1 = 500ms.
      sched.advance(const Duration(milliseconds: 500));
      expect(t.sent.length, 2);
      // Second retransmit at T1*2 = 1000ms later.
      sched.advance(const Duration(milliseconds: 1000));
      expect(t.sent.length, 3);

      // Now respond; further timers must not retransmit.
      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 200,
        reason: 'OK',
      ));
      await handle.finalResponse;
      final before = t.sent.length;
      sched.advance(const Duration(seconds: 30));
      expect(t.sent.length, before);
      await runner.stop();
      await t.close();
    });
  });

  group('TransactionalUacRunner — INVITE', () {
    test('1xx → 2xx confirms dialog; no auto-ACK by tx', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final runner = TransactionalUacRunner(
        transport: t,
        localContact: _localContact,
        scheduler: sched,
        timers: _testTimers,
      )..start();

      final handle = await runner.invite(_invite(), _peerEp);
      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 180,
        reason: 'Ringing',
        toTag: 'srv',
        contact: '<sip:bob@192.0.2.30:5060>',
      ));
      // Allow event delivery.
      await Future<void>.delayed(Duration.zero);
      expect(handle.dialog, isNotNull);
      expect(handle.dialog!.state, DialogState.early);

      final beforeFinal = t.sent.length;
      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 200,
        reason: 'OK',
        toTag: 'srv',
        contact: '<sip:bob@192.0.2.30:5060>',
      ));
      final rsp = await handle.finalResponse;
      expect(rsp.statusCode, 200);
      expect(handle.dialog!.state, DialogState.confirmed);
      // §17.1.1.2: the INVITE client tx terminates on 2xx without
      // sending an ACK — only the TU's manual ack() should send one.
      expect(t.sent.length, beforeFinal);

      await handle.ack();
      final ack = _parseRequest(t.sent.last.bytes);
      expect(ack.method, 'ACK');
      // Fresh branch for the end-to-end ACK.
      expect(ack.parseVias().single.branch, isNot(handle.branch));
      sched.drain();
      await runner.stop();
      await t.close();
    });

    test('non-2xx final → INVITE client tx auto-ACKs in-transaction',
        () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final runner = TransactionalUacRunner(
        transport: t,
        localContact: _localContact,
        scheduler: sched,
        timers: _testTimers,
      )..start();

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

      // INVITE + auto-ACK by the FSM.
      expect(t.sent, hasLength(2));
      final ack = _parseRequest(t.sent.last.bytes);
      expect(ack.method, 'ACK');
      // §17.1.1.3: in-transaction ACK shares the INVITE branch.
      expect(ack.parseVias().single.branch, inviteBranch);
      // No stored dialog for a failed INVITE.
      expect(runner.dialogStore.all, isEmpty);
      sched.drain();
      await runner.stop();
      await t.close();
    });

    test('cancel() opens its own non-INVITE client tx', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final runner = TransactionalUacRunner(
        transport: t,
        localContact: _localContact,
        scheduler: sched,
        timers: _testTimers,
      )..start();

      final handle = await runner.invite(_invite(), _peerEp);
      // Receive a provisional so CANCEL has something to cancel.
      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 180,
        reason: 'Ringing',
        toTag: 'srv',
        contact: '<sip:bob@192.0.2.30:5060>',
      ));
      await Future<void>.delayed(Duration.zero);

      final beforeCancel = t.sent.length;
      await handle.cancel();
      expect(t.sent.length, beforeCancel + 1);
      final cancel = _parseRequest(t.sent.last.bytes);
      expect(cancel.method, 'CANCEL');
      expect(cancel.parseVias().single.branch, handle.branch);
      // CANCEL tx is registered alongside INVITE tx.
      expect(manager(runner).activeCount, 2);
      sched.drain();
      await runner.stop();
      await t.close();
    });

    test('Timer B (INVITE timeout) surfaces timeout exception', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final runner = TransactionalUacRunner(
        transport: t,
        localContact: _localContact,
        scheduler: sched,
        timers: _testTimers,
      )..start();

      final handle = await runner.invite(_invite(), _peerEp);
      sched.advance(_testTimers.sixtyFourT1 + const Duration(milliseconds: 1));
      await expectLater(
        handle.finalResponse,
        throwsA(isA<UacTransactionTimeoutException>()),
      );
      sched.drain();
      await runner.stop();
      await t.close();
    });

    test('transport send failure is swallowed; Timer F still fires',
        () async {
      Object? observedError;
      final t = _FakeTransport()..failNextSend = true;
      final sched = FakeScheduler();
      final runner = TransactionalUacRunner(
        transport: t,
        localContact: _localContact,
        scheduler: sched,
        timers: _testTimers,
        onError: (e, _) => observedError = e,
      )..start();

      final handle = await runner.send(_options(), _peerEp);
      // Let microtasks deliver the async send failure to onError.
      await Future<void>.delayed(Duration.zero);
      expect(observedError, isA<SocketException>());

      sched.advance(_testTimers.sixtyFourT1 + const Duration(milliseconds: 1));
      await expectLater(
        handle.finalResponse,
        throwsA(isA<UacTransactionTimeoutException>()),
      );
      sched.advance(_testTimers.sixtyFourT1 + const Duration(milliseconds: 1));
      await expectLater(
        handle.finalResponse,
        throwsA(isA<UacTransactionTimeoutException>()),
      );
      sched.drain();
      await runner.stop();
      await t.close();
    });
  });

  group('TransactionalUacRunner — PRACK (RFC 3262)', () {
    String reliableProvisional({
      required Uint8List forRequest,
      required int rseq,
      required String toTag,
    }) {
      final req = _parseRequest(forRequest);
      final via = req.firstHeader('via')!.value();
      final from = req.firstHeader('from')!.value();
      final callId = req.callId!;
      final cseq = req.parseCSeq();
      final to = req.parseTo();
      final toLine =
          '${to.hasAngleBrackets || to.displayName != null ? '<${to.uri}>' : '${to.uri}'};tag=$toTag';
      return 'SIP/2.0 183 Session Progress\r\n'
          'Via: $via\r\n'
          'From: $from\r\n'
          'To: $toLine\r\n'
          'Call-ID: $callId\r\n'
          'CSeq: ${cseq.sequence} ${cseq.method}\r\n'
          'Contact: <sip:bob@192.0.2.30:5060>\r\n'
          'Require: 100rel\r\n'
          'RSeq: $rseq\r\n'
          'Content-Length: 0\r\n\r\n';
    }

    test('auto-sends PRACK with RAck on reliable 1xx', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final runner = TransactionalUacRunner(
        transport: t,
        localContact: _localContact,
        scheduler: sched,
        timers: _testTimers,
        autoPrack: true,
      )..start();

      final handle = await runner.send(_invite(), _peerEp);
      final invite = _parseRequest(handle.requestBytes);
      expect(t.sent, hasLength(1));

      t.receive(reliableProvisional(
        forRequest: handle.requestBytes,
        rseq: 1,
        toTag: 'bob-1',
      ));
      await Future<void>.delayed(Duration.zero);

      final prack = t.sent
          .map((s) => _parseRequest(s.bytes))
          .firstWhere((r) => r.method == 'PRACK');
      expect(prack.callId, invite.callId);
      expect(prack.parseTo().tag, 'bob-1');
      expect(prack.firstHeader('rack')?.value(),
          '1 ${invite.parseCSeq().sequence} INVITE');

      // Retransmitted reliable 1xx with same RSeq must not produce
      // a second PRACK.
      t.receive(reliableProvisional(
        forRequest: handle.requestBytes,
        rseq: 1,
        toTag: 'bob-1',
      ));
      await Future<void>.delayed(Duration.zero);
      final prackCount =
          t.sent.where((s) => _parseRequest(s.bytes).method == 'PRACK').length;
      expect(prackCount, 1);

      // Final 200 OK then ACK completes the INVITE cleanly.
      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 200,
        reason: 'OK',
        toTag: 'bob-1',
        contact: '<sip:bob@192.0.2.30:5060>',
      ));
      final fin = await handle.finalResponse
          .timeout(const Duration(seconds: 1));
      expect(fin.statusCode, 200);

      sched.drain();
      await runner.stop();
      await t.close();
    });

    test('does not PRACK an unreliable 1xx', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final runner = TransactionalUacRunner(
        transport: t,
        localContact: _localContact,
        scheduler: sched,
        timers: _testTimers,
        autoPrack: true,
      )..start();

      final handle = await runner.send(_invite(), _peerEp);
      // 180 Ringing WITHOUT Require: 100rel / RSeq.
      t.receive(_response(
        forRequest: handle.requestBytes,
        status: 180,
        reason: 'Ringing',
        toTag: 'bob-2',
        contact: '<sip:bob@192.0.2.30:5060>',
      ));
      await Future<void>.delayed(Duration.zero);

      expect(
        t.sent.where((s) => _parseRequest(s.bytes).method == 'PRACK'),
        isEmpty,
      );

      sched.drain();
      await runner.stop();
      await t.close();
    });

    test('autoPrack=false leaves reliable 1xx for the application',
        () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final runner = TransactionalUacRunner(
        transport: t,
        localContact: _localContact,
        scheduler: sched,
        timers: _testTimers,
      )..start();

      final handle = await runner.send(_invite(), _peerEp);
      t.receive(reliableProvisional(
        forRequest: handle.requestBytes,
        rseq: 1,
        toTag: 'bob-3',
      ));
      await Future<void>.delayed(Duration.zero);

      expect(
        t.sent.where((s) => _parseRequest(s.bytes).method == 'PRACK'),
        isEmpty,
      );

      sched.drain();
      await runner.stop();
      await t.close();
    });
  });
}

// Test-only accessor: peek at the manager attached to the runner.
TransactionManager manager(TransactionalUacRunner r) => r.manager;
