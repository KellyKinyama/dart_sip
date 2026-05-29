@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_testnet/sip_testnet.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _parser = SipParser();

Endpoint _ep(int port) => Endpoint(
  address: InternetAddress('127.0.0.1'),
  port: port,
  protocol: TransportProtocol.udp,
);

String _inviteWire({
  required String branch,
  String fromHost = '127.0.0.1',
  int fromPort = 6001,
}) =>
    'INVITE sip:bob@127.0.0.1 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP $fromHost:$fromPort;branch=$branch\r\n'
    'Max-Forwards: 70\r\n'
    'To: <sip:bob@127.0.0.1>\r\n'
    'From: <sip:alice@127.0.0.1>;tag=uac1\r\n'
    'Call-ID: lossy-call\r\n'
    'CSeq: 1 INVITE\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

String _okFor(SipRequest invite, {String toTag = 'uas1'}) {
  final via = invite.firstHeader('via')!.value();
  final from = invite.firstHeader('from')!.value();
  final toRaw = invite.firstHeader('to')!.value();
  final to = toRaw.contains(';tag=') ? toRaw : '$toRaw;tag=$toTag';
  final callId = invite.firstHeader('call-id')!.value();
  final cseq = invite.firstHeader('cseq')!.value();
  return 'SIP/2.0 200 OK\r\n'
      'Via: $via\r\n'
      'From: $from\r\n'
      'To: $to\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: $cseq\r\n'
      'Content-Length: 0\r\n'
      '\r\n';
}

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

/// Pump the FakeScheduler + microtask queue until both are quiet.
/// Needed because broadcast stream listeners (transport.incoming) fire
/// asynchronously: a scheduled delivery enqueues a microtask, which can
/// in turn enqueue more scheduler tasks. We use `advance(Duration.zero)`
/// (not `drain`) so we only fire tasks that are already due — otherwise
/// pending Timer A retransmissions would all run before the response
/// microtask had a chance to terminate the transaction.
Future<void> _settle(FakeScheduler sched) async {
  for (var i = 0; i < 64; i++) {
    sched.advance(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    // Stop when nothing fired this round and the microtask queue is
    // empty (approximated by two consecutive idle flushes above).
    if (sched.pendingDelays.isEmpty ||
        sched.pendingDelays.first > Duration.zero) {
      return;
    }
  }
}

/// Like [_settle] but also advances virtual time in small steps so that
/// timer-driven retransmissions get a chance to interleave with
/// microtask-delivered responses.
Future<void> _settleAdvance(
  FakeScheduler sched,
  Duration total, {
  Duration step = const Duration(milliseconds: 100),
}) async {
  var elapsed = Duration.zero;
  while (elapsed < total) {
    sched.advance(step);
    elapsed += step;
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
  }
  await _settle(sched);
}

/// Wires up: UAC TransactionManager <-tA-> VirtualNetwork <-tB-> echo-UAS.
/// Returns a record so tests can drive + inspect.
Future<
  ({
    FakeScheduler sched,
    VirtualNetwork net,
    VirtualSipTransport tA,
    VirtualSipTransport tB,
    TransactionManager mgr,
    Endpoint uac,
    Endpoint uas,
    List<SipRequest> uasReceived,
    List<int> uasResponseSendCount,
  })
>
_wire({required NetworkPolicy policy, int seed = 42}) async {
  final sched = FakeScheduler();
  final net = VirtualNetwork(scheduler: sched, policy: policy, seed: seed);
  final uac = _ep(6001);
  final uas = _ep(6002);
  final tA = VirtualSipTransport(network: net, endpoint: uac);
  final tB = VirtualSipTransport(network: net, endpoint: uas);
  await tA.start();
  await tB.start();

  final mgr = TransactionManager(
    scheduler: sched,
    send: (b, d) => tA.send(b, d),
  );
  tA.incoming.listen(mgr.handle);

  final uasReceived = <SipRequest>[];
  final uasResponseSendCount = <int>[0];
  tB.incoming.listen((inbound) {
    final msg = inbound.message;
    if (msg is! SipRequest || msg.method != 'INVITE') return;
    uasReceived.add(msg);
    // Always re-send 200 OK on every INVITE (retransmission absorbs as
    // a real InviteServerTransaction would). Destination is the UAC.
    final ok = _bytes(_okFor(msg));
    uasResponseSendCount[0]++;
    tB.send(ok, uac);
  });

  return (
    sched: sched,
    net: net,
    tA: tA,
    tB: tB,
    mgr: mgr,
    uac: uac,
    uas: uas,
    uasReceived: uasReceived,
    uasResponseSendCount: uasResponseSendCount,
  );
}

void main() {
  group('TransactionManager over VirtualNetwork', () {
    test('zero loss: INVITE -> 200 OK terminates the client tx', () async {
      final w = await _wire(policy: NetworkPolicy.ideal);
      addTearDown(() async {
        await w.tA.close();
        await w.tB.close();
      });

      final bytes = _bytes(_inviteWire(branch: 'z9hG4bK-clean'));
      final invite = _parser.parse(bytes) as SipRequest;

      final finals = <SipResponse>[];
      final timeouts = <TransactionTimeoutEvent>[];
      final tx = w.mgr.startInviteClient(
        request: invite,
        requestBytes: bytes,
        destination: w.uas,
      );
      tx.events.listen((e) {
        if (e is FinalResponseEvent) finals.add(e.response);
        if (e is TransactionTimeoutEvent) timeouts.add(e);
      });

      // Drain everything scheduled so far (delivery is via scheduler).
      await _settle(w.sched);

      expect(w.uasReceived, hasLength(1));
      expect(finals, hasLength(1));
      expect(finals.single.statusCode, 200);
      expect(timeouts, isEmpty);
      expect(tx.state, TransactionState.terminated);
      expect(w.mgr.activeCount, 0);
    });

    test(
      'lossy network: Timer A retransmissions eventually deliver a 200 OK',
      () async {
        // 30% loss is enough to drop the first INVITE attempt under
        // seed=7 (verified deterministically) but Timer A retransmits.
        final w = await _wire(policy: const NetworkPolicy(loss: 0.3), seed: 7);
        addTearDown(() async {
          await w.tA.close();
          await w.tB.close();
        });

        final bytes = _bytes(_inviteWire(branch: 'z9hG4bK-lossy'));
        final invite = _parser.parse(bytes) as SipRequest;

        final finals = <SipResponse>[];
        final timeouts = <TransactionTimeoutEvent>[];
        final tx = w.mgr.startInviteClient(
          request: invite,
          requestBytes: bytes,
          destination: w.uas,
        );
        tx.events.listen((e) {
          if (e is FinalResponseEvent) finals.add(e.response);
          if (e is TransactionTimeoutEvent) timeouts.add(e);
        });

        // Drive virtual time well past 64*T1 (= 32s) so Timer A has
        // exhausted its doublings AND Timer B would have fired if no
        // 200 ever made it back.
        await _settleAdvance(w.sched, const Duration(seconds: 40));

        expect(
          timeouts,
          isEmpty,
          reason: 'a 200 OK should have landed before Timer B',
        );
        expect(finals, isNotEmpty);
        expect(finals.first.statusCode, 200);
        expect(tx.state, TransactionState.terminated);

        // Loss really happened: more INVITEs were sent than delivered.
        final sent = w.net.sendCount(w.uac, w.uas);
        final delivered = w.net.deliveredCount(w.uac, w.uas);
        expect(
          sent,
          greaterThan(delivered),
          reason: 'expected at least one INVITE drop under loss=0.3',
        );
        expect(delivered, greaterThanOrEqualTo(1));
      },
    );

    test('total black-hole: Timer B fires a TransactionTimeoutEvent', () async {
      // loss=1.0 — nothing leaves the UAC side. UAS never sees anything.
      final w = await _wire(policy: const NetworkPolicy(loss: 1.0));
      addTearDown(() async {
        await w.tA.close();
        await w.tB.close();
      });

      final bytes = _bytes(_inviteWire(branch: 'z9hG4bK-blackhole'));
      final invite = _parser.parse(bytes) as SipRequest;

      final finals = <SipResponse>[];
      final timeouts = <TransactionTimeoutEvent>[];
      final tx = w.mgr.startInviteClient(
        request: invite,
        requestBytes: bytes,
        destination: w.uas,
      );
      tx.events.listen((e) {
        if (e is FinalResponseEvent) finals.add(e.response);
        if (e is TransactionTimeoutEvent) timeouts.add(e);
      });

      // 64*T1 with default T1=500ms is 32s; advance well past it.
      await _settleAdvance(w.sched, const Duration(seconds: 35));

      expect(w.uasReceived, isEmpty);
      expect(finals, isEmpty);
      expect(timeouts, hasLength(1));
      expect(tx.state, TransactionState.terminated);

      // All UAC->UAS sends were dropped, none delivered.
      expect(w.net.sendCount(w.uac, w.uas), greaterThan(1));
      expect(w.net.deliveredCount(w.uac, w.uas), 0);
    });
  });
}
