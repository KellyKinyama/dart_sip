import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

void main() {
  group('StatefulProxy', () {
    late _FakeScheduler scheduler;
    late List<_Sent> sent;
    late TransactionManager manager;
    late StatefulProxy proxy;
    late Endpoint proxyEp;
    late Endpoint uacEp;
    late Endpoint uasEp;
    const parser = SipParser();

    setUp(() {
      scheduler = _FakeScheduler();
      sent = <_Sent>[];
      proxyEp = _ep('127.0.0.1', 5060);
      uacEp = _ep('127.0.0.1', 6001);
      uasEp = _ep('127.0.0.1', 7001);
      manager = TransactionManager(
        scheduler: scheduler,
        send: (bytes, dest) => sent.add(_Sent(bytes, dest)),
      );
      proxy = StatefulProxy(
        localEndpoint: proxyEp,
        transactionManager: manager,
        resolveRequestUri: (uri) async => uasEp,
      );
    });

    InboundSipMessage inbound(String wire, Endpoint source) {
      final msg = parser.parse(_wire(wire));
      return InboundSipMessage(
        message: msg,
        source: source,
        local: proxyEp,
        receivedAt: DateTime.now(),
      );
    }

    test('forwards a new INVITE to the resolved next hop', () async {
      final invite = _invite(branch: 'z9hG4bK-uac-1');
      await proxy.handleInbound(inbound(invite, uacEp));

      expect(sent, hasLength(1), reason: 'one forwarded INVITE');
      final fwd = parser.parse(sent.single.bytes) as SipRequest;
      expect(fwd.method, 'INVITE');
      expect(sent.single.destination, uasEp);
      final vias = fwd.parseVias();
      expect(vias.length, 2);
      expect(vias.first.host, '127.0.0.1');
      expect(vias.first.port, 5060);
      expect(vias.first.branch, startsWith('z9hG4bK-prx-'));
      expect(fwd.firstHeader('max-forwards')!.value().trim(), '69');
      expect(manager.activeCount, 2, reason: 'one server + one client tx');
    });

    test('absorbs an INVITE retransmission without re-forwarding', () async {
      final invite = _invite(branch: 'z9hG4bK-uac-2');
      await proxy.handleInbound(inbound(invite, uacEp));
      await proxy.handleInbound(inbound(invite, uacEp));
      await proxy.handleInbound(inbound(invite, uacEp));

      expect(
        sent,
        hasLength(1),
        reason: 'only the first INVITE produces an outbound forward',
      );
    });

    test('relays a 200 OK back through the server tx (Via popped)', () async {
      final invite = _invite(branch: 'z9hG4bK-uac-3');
      await proxy.handleInbound(inbound(invite, uacEp));

      // UAS replies 200 OK to whatever the proxy forwarded.
      final fwd = parser.parse(sent.single.bytes) as SipRequest;
      sent.clear();
      final ok = _response(fwd, 200, 'OK', toTag: 'uas');
      await proxy.handleInbound(inbound(ok, uasEp));

      expect(sent, hasLength(1), reason: 'proxy relays response to UAC');
      expect(sent.single.destination, uacEp);
      final relayed = parser.parse(sent.single.bytes) as SipResponse;
      expect(relayed.statusCode, 200);
      expect(relayed.parseVias().length, 1, reason: 'top Via popped');
    });

    test('replies 483 when Max-Forwards is 0', () async {
      final invite = _invite(branch: 'z9hG4bK-uac-4', maxForwards: 0);
      await proxy.handleInbound(inbound(invite, uacEp));

      expect(sent, hasLength(1));
      final resp = parser.parse(sent.single.bytes) as SipResponse;
      expect(resp.statusCode, 483);
      expect(sent.single.destination, uacEp);
    });

    test('synthesizes 408 when the upstream client tx times out', () async {
      final invite = _invite(branch: 'z9hG4bK-uac-5');
      await proxy.handleInbound(inbound(invite, uacEp));

      // First send is the initial forward. Advance through Timer B
      // (64 * T1 = 32s) — Timer A retransmissions accumulate too.
      sent.clear();
      scheduler.advance(const Duration(seconds: 32));
      // Let the awaited stream event drain.
      await Future<void>.delayed(Duration.zero);

      // After Timer B the proxy should have emitted a 408 toward UAC.
      final reply = sent.firstWhere(
        (s) => _isResponse(s.bytes),
        orElse: () => throw StateError('no response emitted; sent=$sent'),
      );
      final resp = parser.parse(reply.bytes) as SipResponse;
      expect(resp.statusCode, 408);
      expect(reply.destination, uacEp);
    });

    test('non-INVITE: relays a 200 OK and absorbs retransmits', () async {
      final reg = _register(branch: 'z9hG4bK-reg-1');
      await proxy.handleInbound(inbound(reg, uacEp));
      await proxy.handleInbound(inbound(reg, uacEp)); // retransmission

      expect(sent, hasLength(1), reason: 'single forward for non-INVITE');
      final fwd = parser.parse(sent.single.bytes) as SipRequest;
      expect(fwd.method, 'REGISTER');

      sent.clear();
      final ok = _response(fwd, 200, 'OK', toTag: 'r');
      await proxy.handleInbound(inbound(ok, uasEp));

      expect(sent, hasLength(1));
      final resp = parser.parse(sent.single.bytes) as SipResponse;
      expect(resp.statusCode, 200);
      expect(resp.parseVias().length, 1);
    });

    test('CANCEL with no matching INVITE is forwarded statefully', () async {
      // No INVITE was ever proxied — proxy falls through to normal
      // non-INVITE forwarding per RFC 3261 §16.10.
      final cancel = _cancel(branch: 'z9hG4bK-cncl-orphan');
      await proxy.handleInbound(inbound(cancel, uacEp));
      expect(sent, hasLength(1), reason: 'forwarded as plain non-INVITE');
      final fwd = parser.parse(sent.single.bytes) as SipRequest;
      expect(fwd.method, 'CANCEL');
      expect(fwd.parseVias().length, 2, reason: 'proxy added its Via');
      expect(sent.single.destination, uasEp);
    });

    test(
      'CANCEL matching an in-flight INVITE: 200 OK + upstream CANCEL',
      () async {
        const branch = 'z9hG4bK-uac-cncl';
        // Step 1: INVITE goes through.
        await proxy.handleInbound(inbound(_invite(branch: branch), uacEp));
        expect(sent, hasLength(1));
        final fwdInvite = parser.parse(sent.single.bytes) as SipRequest;
        expect(fwdInvite.method, 'INVITE');
        sent.clear();

        // Step 2: UAS sends 100 Trying so the INVITE server tx moves to
        // Proceeding (not strictly required but realistic).
        final trying = _response(fwdInvite, 100, 'Trying', toTag: 't');
        await proxy.handleInbound(inbound(trying, uasEp));
        // 100 should have been relayed back to UAC.
        expect(sent, hasLength(1));
        expect(
          (parser.parse(sent.single.bytes) as SipResponse).statusCode,
          100,
        );
        sent.clear();

        // Step 3: UAC sends CANCEL with the SAME branch as the INVITE.
        await proxy.handleInbound(inbound(_cancel(branch: branch), uacEp));

        // Expect two sends: 200 OK to CANCEL downstream + CANCEL upstream.
        expect(sent.length, 2, reason: '200 OK + upstream CANCEL');
        final downstreamReply = sent.firstWhere((s) => s.destination == uacEp);
        final upstreamCancel = sent.firstWhere((s) => s.destination == uasEp);

        final ok = parser.parse(downstreamReply.bytes) as SipResponse;
        expect(ok.statusCode, 200);

        final upCancel = parser.parse(upstreamCancel.bytes) as SipRequest;
        expect(upCancel.method, 'CANCEL');
        // Upstream CANCEL must carry the same branch as the outbound
        // INVITE so the UAS matches it (§9.1).
        expect(
          upCancel.parseVias().first.branch,
          fwdInvite.parseVias().first.branch,
        );
        // And the same CSeq number, but with method CANCEL.
        expect(upCancel.firstHeader('cseq')!.value().trim(), '1 CANCEL');
      },
    );

    test(
      'Record-Route header is inserted on outbound INVITE when enabled',
      () async {
        proxy = StatefulProxy(
          localEndpoint: proxyEp,
          transactionManager: manager,
          resolveRequestUri: (uri) async => uasEp,
          recordRoute: true,
        );
        await proxy.handleInbound(
          inbound(_invite(branch: 'z9hG4bK-rr-1'), uacEp),
        );
        expect(sent, hasLength(1));
        final fwd = parser.parse(sent.single.bytes) as SipRequest;
        final rr = fwd.firstHeader('record-route');
        expect(rr, isNotNull, reason: 'Record-Route must be inserted');
        expect(rr!.value(), contains(';lr'));
        expect(rr.value(), contains('127.0.0.1:5060'));
      },
    );

    test(
      'Record-Route is NOT inserted on non-dialog-creating methods',
      () async {
        proxy = StatefulProxy(
          localEndpoint: proxyEp,
          transactionManager: manager,
          resolveRequestUri: (uri) async => uasEp,
          recordRoute: true,
        );
        await proxy.handleInbound(
          inbound(_register(branch: 'z9hG4bK-rr-reg'), uacEp),
        );
        final fwd = parser.parse(sent.single.bytes) as SipRequest;
        expect(fwd.firstHeader('record-route'), isNull);
      },
    );

    test('Loose routing: pops our own Route on in-dialog request', () async {
      // Simulate a re-INVITE coming back through us via Record-Route.
      const reInvite =
          'INVITE sip:bob@uas.test:7001 SIP/2.0\r\n'
          'Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-lr-1\r\n'
          'Route: <sip:127.0.0.1:5060;lr>\r\n'
          'Max-Forwards: 70\r\n'
          'To: <sip:bob@uas.test:7001>;tag=uas\r\n'
          'From: <sip:alice@uac.test>;tag=a\r\n'
          'Call-ID: c-lr-1\r\n'
          'CSeq: 2 INVITE\r\n'
          'Content-Length: 0\r\n'
          '\r\n';
      await proxy.handleInbound(inbound(reInvite, uacEp));
      expect(sent, hasLength(1));
      final fwd = parser.parse(sent.single.bytes) as SipRequest;
      // Our Route is gone; no Route headers should remain.
      expect(fwd.firstHeader('route'), isNull);
      // Destination still resolved from Request-URI (no extra Route).
      expect(sent.single.destination, uasEp);
    });

    test(
      'Loose routing: remaining Route after ours dictates next hop',
      () async {
        // The dialog has TWO proxies in the Route set; we pop ours and
        // forward to the next one regardless of Request-URI.
        final nextProxy = _ep('127.0.0.1', 8888);
        proxy = StatefulProxy(
          localEndpoint: proxyEp,
          transactionManager: manager,
          // Request-URI resolver would point at UAS, but the Route set
          // overrides it.
          resolveRequestUri: (uri) async {
            if (uri.host == '127.0.0.1' && uri.port == 8888) return nextProxy;
            return uasEp;
          },
        );
        const reInvite =
            'INVITE sip:bob@uas.test:7001 SIP/2.0\r\n'
            'Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-lr-2\r\n'
            'Route: <sip:127.0.0.1:5060;lr>, <sip:127.0.0.1:8888;lr>\r\n'
            'Max-Forwards: 70\r\n'
            'To: <sip:bob@uas.test:7001>;tag=uas\r\n'
            'From: <sip:alice@uac.test>;tag=a\r\n'
            'Call-ID: c-lr-2\r\n'
            'CSeq: 2 INVITE\r\n'
            'Content-Length: 0\r\n'
            '\r\n';
        await proxy.handleInbound(inbound(reInvite, uacEp));
        expect(sent.single.destination, nextProxy);
        final fwd = parser.parse(sent.single.bytes) as SipRequest;
        // The next-hop Route remains in the forwarded request.
        expect(fwd.firstHeader('route')!.value(), contains('8888'));
      },
    );

    test('2xx ACK is forwarded statelessly (no client tx)', () async {
      const ack =
          'ACK sip:bob@uas.test:7001 SIP/2.0\r\n'
          'Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-ack-1\r\n'
          'Route: <sip:127.0.0.1:5060;lr>\r\n'
          'Max-Forwards: 70\r\n'
          'To: <sip:bob@uas.test:7001>;tag=uas\r\n'
          'From: <sip:alice@uac.test>;tag=a\r\n'
          'Call-ID: c-ack-1\r\n'
          'CSeq: 1 ACK\r\n'
          'Content-Length: 0\r\n'
          '\r\n';
      final before = manager.activeCount;
      await proxy.handleInbound(inbound(ack, uacEp));
      expect(manager.activeCount, before, reason: 'no transaction created');
      expect(sent, hasLength(1));
      final fwd = parser.parse(sent.single.bytes) as SipRequest;
      expect(fwd.method, 'ACK');
      expect(fwd.firstHeader('route'), isNull);
      expect(fwd.firstHeader('max-forwards')!.value().trim(), '69');
    });

    test('terminates client tx on upstream transport failure (503)', () async {
      // Reconfigure the manager to throw on send so the first forward
      // surfaces a TransportFailureEvent.
      var sendCount = 0;
      final failManager = TransactionManager(
        scheduler: scheduler,
        send: (bytes, dest) {
          sendCount++;
          if (sendCount == 1) throw const SocketException('boom');
          sent.add(_Sent(bytes, dest));
        },
      );
      final failProxy = StatefulProxy(
        localEndpoint: proxyEp,
        transactionManager: failManager,
        resolveRequestUri: (uri) async => uasEp,
      );
      final invite = _invite(branch: 'z9hG4bK-uac-6');
      await failProxy.handleInbound(inbound(invite, uacEp));
      // Let the proxy's stream subscription drain the TransportFailure.
      await Future<void>.delayed(Duration.zero);

      expect(sent, hasLength(1), reason: '503 sent on second send call');
      final resp = parser.parse(sent.single.bytes) as SipResponse;
      expect(resp.statusCode, 503);
    });

    test(
      'stampNat: stamps received= and rport= on the client Via when source disagrees',
      () async {
        final natProxy = StatefulProxy(
          localEndpoint: proxyEp,
          transactionManager: manager,
          resolveRequestUri: (uri) async => uasEp,
          stampNat: true,
        );
        // UAC sits behind NAT: advertises 10.0.0.5:5060 in its Via but
        // the packet actually arrives from 203.0.113.7:32011.
        final nattedSource = _ep('203.0.113.7', 32011);
        const wire =
            'INVITE sip:bob@uas.test:7001 SIP/2.0\r\n'
            'Via: SIP/2.0/UDP 10.0.0.5:5060;rport;branch=z9hG4bK-nat-1\r\n'
            'Max-Forwards: 70\r\n'
            'To: <sip:bob@uas.test:7001>\r\n'
            'From: <sip:alice@uac.test>;tag=a\r\n'
            'Call-ID: c-nat-1\r\n'
            'CSeq: 1 INVITE\r\n'
            'Content-Length: 0\r\n'
            '\r\n';
        await natProxy.handleInbound(inbound(wire, nattedSource));

        expect(sent, hasLength(1));
        final fwd = parser.parse(sent.single.bytes) as SipRequest;
        final vias = fwd.parseVias();
        expect(vias.length, 2);
        // Second Via (the UAC's) now carries the NAT stamp.
        expect(vias[1].host, '10.0.0.5');
        expect(vias[1].received, '203.0.113.7');
        expect(vias[1].rport, 32011);
      },
    );

    test('stampNat: no-op when stampNat is off (default)', () async {
      final nattedSource = _ep('203.0.113.7', 32011);
      const wire =
          'INVITE sip:bob@uas.test:7001 SIP/2.0\r\n'
          'Via: SIP/2.0/UDP 10.0.0.5:5060;rport;branch=z9hG4bK-nat-2\r\n'
          'Max-Forwards: 70\r\n'
          'To: <sip:bob@uas.test:7001>\r\n'
          'From: <sip:alice@uac.test>;tag=a\r\n'
          'Call-ID: c-nat-2\r\n'
          'CSeq: 1 INVITE\r\n'
          'Content-Length: 0\r\n'
          '\r\n';
      await proxy.handleInbound(inbound(wire, nattedSource));

      final fwd = parser.parse(sent.single.bytes) as SipRequest;
      final vias = fwd.parseVias();
      expect(
        vias[1].received,
        isNull,
        reason: 'default proxy must not mutate the client Via',
      );
      expect(vias[1].rport, isNull);
    });
  });
}

// ---------------- helpers ----------------

bool _isResponse(Uint8List bytes) =>
    bytes.length >= 4 &&
    bytes[0] == 0x53 &&
    bytes[1] == 0x49 &&
    bytes[2] == 0x50 &&
    bytes[3] == 0x2F;

Uint8List _wire(String s) => Uint8List.fromList(utf8.encode(s));

Endpoint _ep(String host, int port) => Endpoint(
  address: InternetAddress(host),
  port: port,
  protocol: TransportProtocol.udp,
);

String _invite({required String branch, int maxForwards = 70}) =>
    'INVITE sip:bob@uas.test:7001 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:6001;branch=$branch\r\n'
    'Max-Forwards: $maxForwards\r\n'
    'To: <sip:bob@uas.test:7001>\r\n'
    'From: <sip:alice@uac.test>;tag=a\r\n'
    'Call-ID: c-$branch\r\n'
    'CSeq: 1 INVITE\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

String _register({required String branch}) =>
    'REGISTER sip:registrar.test:7001 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:6001;branch=$branch\r\n'
    'Max-Forwards: 70\r\n'
    'To: <sip:alice@uac.test>\r\n'
    'From: <sip:alice@uac.test>;tag=a\r\n'
    'Call-ID: c-$branch\r\n'
    'CSeq: 1 REGISTER\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

String _cancel({required String branch}) =>
    'CANCEL sip:bob@uas.test:7001 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:6001;branch=$branch\r\n'
    'Max-Forwards: 70\r\n'
    'To: <sip:bob@uas.test:7001>\r\n'
    'From: <sip:alice@uac.test>;tag=a\r\n'
    'Call-ID: c-$branch\r\n'
    'CSeq: 1 CANCEL\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

String _response(
  SipRequest req,
  int status,
  String reason, {
  required String toTag,
}) {
  final viaLines = StringBuffer();
  for (final h in req.headersOf('via')) {
    viaLines.write('Via: ${h.value()}\r\n');
  }
  final toValue = req.firstHeader('to')!.value();
  final toFinal = toValue.contains(';tag=') ? toValue : '$toValue;tag=$toTag';
  return 'SIP/2.0 $status $reason\r\n'
      '$viaLines'
      'From: ${req.firstHeader('from')!.value()}\r\n'
      'To: $toFinal\r\n'
      'Call-ID: ${req.callId}\r\n'
      'CSeq: ${req.firstHeader('cseq')!.value()}\r\n'
      'Content-Length: 0\r\n'
      '\r\n';
}

class _Sent {
  _Sent(this.bytes, this.destination);
  final Uint8List bytes;
  final Endpoint destination;

  @override
  String toString() =>
      '_Sent(${bytes.length}B -> ${destination.address.address}:${destination.port})';
}

/// Inline copy of the FakeScheduler used by `sip_transaction` tests.
/// Replicated here because cross-package `test/` imports aren't allowed.
final class _FakeScheduler implements Scheduler {
  Duration _now = Duration.zero;
  int _seq = 0;
  final List<_FakeTask> _tasks = <_FakeTask>[];

  Duration get now => _now;
  UnmodifiableListView<Duration> get pendingDelays {
    final live = _tasks.where((t) => !t.cancelled).toList()..sort(_cmp);
    return UnmodifiableListView(live.map((t) => t.fireAt - _now).toList());
  }

  @override
  ScheduledTask schedule(Duration delay, void Function() callback) {
    final t = _FakeTask(_now + delay, _seq++, callback);
    _tasks.add(t);
    return t;
  }

  void advance(Duration delta) {
    final target = _now + delta;
    while (true) {
      _tasks.removeWhere((t) => t.cancelled);
      _tasks.sort(_cmp);
      if (_tasks.isEmpty || _tasks.first.fireAt > target) break;
      final next = _tasks.removeAt(0);
      _now = next.fireAt;
      next.fire();
    }
    _now = target;
  }

  static int _cmp(_FakeTask a, _FakeTask b) {
    final c = a.fireAt.compareTo(b.fireAt);
    return c != 0 ? c : a.seq.compareTo(b.seq);
  }
}

final class _FakeTask implements ScheduledTask {
  _FakeTask(this.fireAt, this.seq, this.callback);
  final Duration fireAt;
  final int seq;
  final void Function() callback;
  var cancelled = false;

  void fire() {
    if (cancelled) return;
    callback();
  }

  @override
  void cancel() => cancelled = true;

  @override
  bool get isCancelled => cancelled;
}
