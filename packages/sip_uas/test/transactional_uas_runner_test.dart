import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uas/sip_uas.dart';
import 'package:test/test.dart';

import '../../sip_transaction/test/fake_scheduler.dart';

const _parser = SipParser();

final _localEp = Endpoint(
  address: InternetAddress.loopbackIPv4,
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _peerEp = Endpoint(
  address: InternetAddress('192.0.2.10'),
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _localContact = NameAddr.parse('<sip:uas@127.0.0.1:5060;transport=udp>');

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
    _incoming.add(
      InboundSipMessage(
        message: msg,
        source: from ?? _peerEp,
        local: _localEp,
        receivedAt: DateTime.now(),
      ),
    );
  }
}

const _testTimers = SipTimers(
  t1: Duration(milliseconds: 500),
  t2: Duration(seconds: 4),
);

String _options({String branch = 'z9hG4bK-opt', String callId = 'opt-1'}) =>
    'OPTIONS sip:127.0.0.1:5060 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=$branch\r\n'
    'Max-Forwards: 70\r\n'
    'From: <sip:caller@example.com>;tag=foo\r\n'
    'To: <sip:127.0.0.1:5060>\r\n'
    'Call-ID: $callId\r\n'
    'CSeq: 1 OPTIONS\r\n'
    'Content-Length: 0\r\n\r\n';

String _invite({String branch = 'z9hG4bK-inv', String callId = 'call-1'}) =>
    'INVITE sip:bob@127.0.0.1:5060 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=$branch\r\n'
    'Max-Forwards: 70\r\n'
    'From: "Alice" <sip:alice@atlanta.example>;tag=alice\r\n'
    'To: "Bob" <sip:bob@127.0.0.1:5060>\r\n'
    'Call-ID: $callId\r\n'
    'CSeq: 1 INVITE\r\n'
    'Contact: <sip:alice@192.0.2.10:5060>\r\n'
    'Content-Length: 0\r\n\r\n';

String _ackToNon2xx({
  required String branch,
  required String callId,
  required String toTag,
}) =>
    'ACK sip:bob@127.0.0.1:5060 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=$branch\r\n'
    'Max-Forwards: 70\r\n'
    'From: "Alice" <sip:alice@atlanta.example>;tag=alice\r\n'
    'To: "Bob" <sip:bob@127.0.0.1:5060>;tag=$toTag\r\n'
    'Call-ID: $callId\r\n'
    'CSeq: 1 ACK\r\n'
    'Content-Length: 0\r\n\r\n';

String _ackTo2xx({required String callId, required String toTag}) =>
    'ACK sip:bob@127.0.0.1:5060 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=z9hG4bK-ack-fresh\r\n'
    'Max-Forwards: 70\r\n'
    'From: "Alice" <sip:alice@atlanta.example>;tag=alice\r\n'
    'To: "Bob" <sip:bob@127.0.0.1:5060>;tag=$toTag\r\n'
    'Call-ID: $callId\r\n'
    'CSeq: 1 ACK\r\n'
    'Content-Length: 0\r\n\r\n';

SipResponse _parseResp(Uint8List b) => _parser.parse(b) as SipResponse;

TransactionalUasRunner _make(
  _FakeTransport t, {
  required DialogStore store,
  required FakeScheduler sched,
  UasInviteHandler? onInvite,
  UasInDialogHandler? onInDialog,
  UasAckHandler? onAck,
  UasNonDialogHandler? onNonDialog,
  String localTag = 'uas-tag',
}) =>
    TransactionalUasRunner(
      transport: t,
      dialogStore: store,
      localContact: _localContact,
      scheduler: sched,
      timers: _testTimers,
      localTagGenerator: () => localTag,
      onInvite: onInvite,
      onInDialogRequest: onInDialog,
      onAck: onAck,
      onNonDialogRequest: onNonDialog,
    );

void main() {
  group('TransactionalUasRunner — non-INVITE', () {
    test('OPTIONS dispatched to handler; reply goes via server tx', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final store = InMemoryDialogStore();
      final r = _make(
        t,
        store: store,
        sched: sched,
        onNonDialog: (_) => UasReply.status(200, 'OK'),
      );
      await r.start();
      t.receive(_options());
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(t.sent, hasLength(1));
      expect(_parseResp(t.sent.single.bytes).statusCode, 200);
      // Non-INVITE server tx sticks around for Timer J after final.
      expect(r.activeServerTxCount, 1);
      sched.drain();
      expect(r.activeServerTxCount, 0);
      await r.stop();
      await t.close();
    });

    test('OPTIONS retransmission is absorbed (handler runs once)', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final store = InMemoryDialogStore();
      var calls = 0;
      final r = _make(
        t,
        store: store,
        sched: sched,
        onNonDialog: (_) {
          calls++;
          return UasReply.status(200, 'OK');
        },
      );
      await r.start();
      t.receive(_options());
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      // Retransmit the same OPTIONS.
      t.receive(_options());
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
      // FSM re-sends the cached 200 in response to the retransmit.
      expect(t.sent, hasLength(2));
      expect(_parseResp(t.sent.last.bytes).statusCode, 200);
      sched.drain();
      await r.stop();
      await t.close();
    });

    test('no handler → 405 via server tx', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final store = InMemoryDialogStore();
      final r = _make(t, store: store, sched: sched);
      await r.start();
      t.receive(_options());
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(_parseResp(t.sent.single.bytes).statusCode, 405);
      sched.drain();
      await r.stop();
      await t.close();
    });
  });

  group('TransactionalUasRunner — INVITE', () {
    test(
      'INVITE → 200; retransmitted INVITE absorbed (RFC 6026); 2xx ACK '
      'dispatched',
      () async {
        final t = _FakeTransport();
        final sched = FakeScheduler();
        final store = InMemoryDialogStore();
        Dialog? ackDialog;
        var invites = 0;
        final r = _make(
          t,
          store: store,
          sched: sched,
          onInvite: (_, __) async {
            invites++;
            return UasReply.status(200, 'OK');
          },
          onAck: (d, _) {
            ackDialog = d;
          },
        );
        await r.start();
        t.receive(_invite());
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        expect(_parseResp(t.sent.single.bytes).statusCode, 200);
        // RFC 6026 §7.1: Accepted, not terminated, after the 2xx.
        expect(r.activeServerTxCount, 1);

        // The caller missed the 200 and retransmits: it gets the 200
        // again, and the handler doesn't see a second call.
        t.receive(_invite());
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        expect(invites, 1);
        expect(t.sent, hasLength(2));
        expect(_parseResp(t.sent.last.bytes).statusCode, 200);

        // End-to-end 2xx ACK arrives with a fresh branch.
        t.receive(_ackTo2xx(callId: 'call-1', toTag: 'uas-tag'));
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        expect(ackDialog, isNotNull);
        expect(ackDialog!.state, DialogState.confirmed);
        // Timer L (64*T1) ends the transaction.
        sched.advance(const Duration(seconds: 32));
        await Future<void>.delayed(Duration.zero);
        expect(r.activeServerTxCount, 0);
        sched.drain();
        await r.stop();
        await t.close();
      },
    );

    test('INVITE → 486; FSM auto-retransmits non-2xx until ACK', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final store = InMemoryDialogStore();
      final r = _make(
        t,
        store: store,
        sched: sched,
        onInvite: (_, __) async => UasReply.status(486, 'Busy Here'),
      );
      await r.start();
      t.receive(_invite());
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(t.sent, hasLength(1));
      expect(_parseResp(t.sent.single.bytes).statusCode, 486);
      // Timer G fires at T1; retransmits the 486.
      sched.advance(const Duration(milliseconds: 500));
      expect(t.sent, hasLength(2));
      // ACK to the non-2xx with the same branch should be absorbed
      // by the INVITE server tx, moving it to Confirmed.
      t.receive(
        _ackToNon2xx(branch: 'z9hG4bK-inv', callId: 'call-1', toTag: 'uas-tag'),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      // After Timer I expires (= T4) the tx terminates.
      sched.drain();
      expect(r.activeServerTxCount, 0);
      // No dialog was stored for a non-2xx INVITE.
      expect(store.all, isEmpty);
      await r.stop();
      await t.close();
    });

    test('provisional via ctx routes through server tx', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final store = InMemoryDialogStore();
      final r = _make(
        t,
        store: store,
        sched: sched,
        onInvite: (inb, ctx) async {
          await ctx.sendProvisional(UasReply.status(180, 'Ringing'));
          return UasReply.status(200, 'OK');
        },
      );
      await r.start();
      t.receive(_invite());
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(t.sent, hasLength(2));
      expect(_parseResp(t.sent[0].bytes).statusCode, 180);
      expect(_parseResp(t.sent[1].bytes).statusCode, 200);
      sched.drain();
      await r.stop();
      await t.close();
    });

    test(
      'Timer H (missing ACK) terminates dangling early dialog state',
      () async {
        final t = _FakeTransport();
        final sched = FakeScheduler();
        final store = InMemoryDialogStore();
        final r = _make(
          t,
          store: store,
          sched: sched,
          onInvite: (_, __) async => UasReply.status(486, 'Busy Here'),
        );
        await r.start();
        t.receive(_invite());
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        // Advance past 64*T1 with no ACK → Timer H fires.
        sched.advance(
          _testTimers.sixtyFourT1 + const Duration(milliseconds: 1),
        );
        sched.drain();
        expect(r.activeServerTxCount, 0);
        expect(store.all, isEmpty);
        await r.stop();
        await t.close();
      },
    );

    test('in-dialog BYE → 200; dialog terminated and removed', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final store = InMemoryDialogStore();
      final r = _make(
        t,
        store: store,
        sched: sched,
        onInvite: (_, __) async => UasReply.status(200, 'OK'),
        onInDialog: (d, inb) => UasReply.status(200, 'OK'),
      );
      await r.start();
      t.receive(_invite());
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      t.receive(_ackTo2xx(callId: 'call-1', toTag: 'uas-tag'));
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(store.all, hasLength(1));

      // BYE in-dialog (To-tag = our local tag).
      t.receive(
        'BYE sip:bob@127.0.0.1:5060 SIP/2.0\r\n'
        'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=z9hG4bK-bye\r\n'
        'Max-Forwards: 70\r\n'
        'From: "Alice" <sip:alice@atlanta.example>;tag=alice\r\n'
        'To: "Bob" <sip:bob@127.0.0.1:5060>;tag=uas-tag\r\n'
        'Call-ID: call-1\r\n'
        'CSeq: 2 BYE\r\n'
        'Content-Length: 0\r\n\r\n',
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      final byeResp = _parseResp(t.sent.last.bytes);
      expect(byeResp.statusCode, 200);
      expect(store.all, isEmpty);
      sched.drain();
      await r.stop();
      await t.close();
    });

    test(
      'a BYE retransmitted while its handler works is absorbed, not 500',
      () async {
        final t = _FakeTransport();
        final sched = FakeScheduler();
        final store = InMemoryDialogStore();
        final bridged = Completer<UasReply>();
        var calls = 0;
        final r = _make(
          t,
          store: store,
          sched: sched,
          onInvite: (_, __) async => UasReply.status(200, 'OK'),
          onInDialog: (d, inb) {
            calls++;
            return bridged.future;
          },
        );
        await r.start();
        t.receive(_invite());
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        t.receive(_ackTo2xx(callId: 'call-1', toTag: 'uas-tag'));
        await Future<void>.delayed(Duration.zero);
        final before = t.sent.length;
        const bye = 'BYE sip:bob@127.0.0.1:5060 SIP/2.0\r\n'
            'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=z9hG4bK-bye\r\n'
            'Max-Forwards: 70\r\n'
            'From: "Alice" <sip:alice@atlanta.example>;tag=alice\r\n'
            'To: "Bob" <sip:bob@127.0.0.1:5060>;tag=uas-tag\r\n'
            'Call-ID: call-1\r\n'
            'CSeq: 2 BYE\r\n'
            'Content-Length: 0\r\n\r\n';
        t.receive(bye);
        await Future<void>.delayed(Duration.zero);
        // Retransmitted (timer E) before the B2BUA-style handler answers.
        t.receive(bye);
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        expect(t.sent.length, before, reason: 'nothing sent while working');

        bridged.complete(UasReply.status(200, 'OK'));
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        expect(calls, 1);
        expect(
          [for (final s in t.sent.skip(before)) _parseResp(s.bytes).statusCode],
          [200],
        );
        expect(store.all, isEmpty);
        sched.drain();
        await r.stop();
        await t.close();
      },
    );
  });

  group('TransactionalUasRunner — reliable provisionals (RFC 3262)', () {
    String prack({
      required String callId,
      required String toTag,
      required int rseq,
      required int inviteCseq,
      String branch = 'z9hG4bK-prack-1',
      int cseq = 2,
    }) =>
        'PRACK sip:uas@127.0.0.1:5060;transport=udp SIP/2.0\r\n'
        'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=$branch\r\n'
        'Max-Forwards: 70\r\n'
        'From: "Alice" <sip:alice@atlanta.example>;tag=alice\r\n'
        'To: "Bob" <sip:bob@127.0.0.1:5060>;tag=$toTag\r\n'
        'Call-ID: $callId\r\n'
        'CSeq: $cseq PRACK\r\n'
        'RAck: $rseq $inviteCseq INVITE\r\n'
        'Content-Length: 0\r\n\r\n';

    test(
      'reliable 1xx is sent with Require/RSeq; PRACK completes future',
      () async {
        final t = _FakeTransport();
        final sched = FakeScheduler();
        final store = InMemoryDialogStore();
        var ackedOk = false;
        final r = _make(
          t,
          store: store,
          sched: sched,
          onInvite: (inbound, ctx) async {
            await ctx.sendReliableProvisional(UasReply.ringing());
            ackedOk = true;
            return UasReply.ok(contact: _localContact);
          },
        );
        await r.start();
        t.receive(_invite());
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);

        // The reliable 1xx should have been sent.
        final ringing = t.sent
            .map((s) => _parseResp(s.bytes))
            .firstWhere((m) => m.statusCode == 180);
        expect(ringing.firstHeader('require')?.value(), '100rel');
        final rseq = int.parse(ringing.firstHeader('rseq')!.value().trim());
        expect(rseq, greaterThan(0));
        expect(ackedOk, isFalse);

        // PRACK the reliable 1xx.
        t.receive(
          prack(callId: 'call-1', toTag: 'uas-tag', rseq: rseq, inviteCseq: 1),
        );
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);

        // PRACK ACK'd with 200 and INVITE handler completed with 200.
        final prackOk = t.sent.map((s) => _parseResp(s.bytes)).firstWhere(
              (m) => m.statusCode == 200 && m.parseCSeq().method == 'PRACK',
            );
        expect(prackOk.statusCode, 200);
        final inviteOk = t.sent.map((s) => _parseResp(s.bytes)).firstWhere(
              (m) => m.statusCode == 200 && m.parseCSeq().method == 'INVITE',
            );
        expect(inviteOk.statusCode, 200);
        expect(ackedOk, isTrue);

        sched.drain();
        await r.stop();
        await t.close();
      },
    );

    test('reliable 1xx retransmits on T1 backoff until PRACK', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final store = InMemoryDialogStore();
      final r = _make(
        t,
        store: store,
        sched: sched,
        onInvite: (inbound, ctx) async {
          await ctx.sendReliableProvisional(UasReply.ringing());
          return UasReply.ok(contact: _localContact);
        },
      );
      await r.start();
      t.receive(_invite());
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      int countRinging() =>
          t.sent.where((s) => _parseResp(s.bytes).statusCode == 180).length;
      expect(countRinging(), 1);

      // T1 → first retransmit.
      sched.advance(_testTimers.t1);
      await Future<void>.delayed(Duration.zero);
      expect(countRinging(), 2);
      // 2*T1 → second retransmit.
      sched.advance(_testTimers.t1 * 2);
      await Future<void>.delayed(Duration.zero);
      expect(countRinging(), 3);

      // PRACK halts retransmits.
      final ringing = _parseResp(
        t.sent.firstWhere((s) => _parseResp(s.bytes).statusCode == 180).bytes,
      );
      final rseq = int.parse(ringing.firstHeader('rseq')!.value().trim());
      t.receive(
        prack(callId: 'call-1', toTag: 'uas-tag', rseq: rseq, inviteCseq: 1),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      final before = countRinging();
      sched.advance(_testTimers.t1 * 8);
      await Future<void>.delayed(Duration.zero);
      expect(countRinging(), before);

      sched.drain();
      await r.stop();
      await t.close();
    });

    test('no PRACK within 64*T1 → handler awaits a TimeoutException', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final store = InMemoryDialogStore();
      Object? caught;
      final r = _make(
        t,
        store: store,
        sched: sched,
        onInvite: (inbound, ctx) async {
          try {
            await ctx.sendReliableProvisional(UasReply.ringing());
          } catch (e) {
            caught = e;
          }
          return UasReply.status(504, 'Server Time-out');
        },
      );
      await r.start();
      t.receive(_invite());
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      sched.advance(_testTimers.sixtyFourT1 + const Duration(milliseconds: 1));
      // Let microtasks settle so the handler completes its catch.
      for (var i = 0; i < 8; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(caught, isA<TimeoutException>());

      sched.drain();
      await r.stop();
      await t.close();
    });

    test('PRACK with unknown RAck → 481', () async {
      final t = _FakeTransport();
      final sched = FakeScheduler();
      final store = InMemoryDialogStore();
      final r = _make(
        t,
        store: store,
        sched: sched,
        onInvite: (inbound, ctx) async {
          await ctx.sendReliableProvisional(UasReply.ringing());
          return UasReply.ok(contact: _localContact);
        },
      );
      await r.start();
      t.receive(_invite());
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      // PRACK with a bogus RSeq.
      t.receive(
        prack(callId: 'call-1', toTag: 'uas-tag', rseq: 999999, inviteCseq: 1),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      final prackResp = t.sent
          .map((s) => _parseResp(s.bytes))
          .firstWhere((m) => m.parseCSeq().method == 'PRACK');
      expect(prackResp.statusCode, 481);

      sched.drain();
      await r.stop();
      await t.close();
    });
  });
}
