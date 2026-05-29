import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_testnet/sip_testnet.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

Endpoint _ep(int port) => Endpoint(
  address: InternetAddress('127.0.0.1'),
  port: port,
  protocol: TransportProtocol.udp,
);

Uint8List _options(int port) {
  final s =
      'OPTIONS sip:bob@biloxi.example.com SIP/2.0\r\n'
      'Via: SIP/2.0/UDP host:$port;branch=z9hG4bK-$port\r\n'
      'Max-Forwards: 70\r\n'
      'From: <sip:alice@atlanta.example.com>;tag=a\r\n'
      'To: <sip:bob@biloxi.example.com>\r\n'
      'Call-ID: cid-$port@atlanta.example.com\r\n'
      'CSeq: 1 OPTIONS\r\n'
      'Content-Length: 0\r\n'
      '\r\n';
  return Uint8List.fromList(utf8.encode(s));
}

Future<
  ({
    VirtualNetwork net,
    FakeScheduler sched,
    VirtualSipTransport a,
    VirtualSipTransport b,
  })
>
_wire({NetworkPolicy policy = NetworkPolicy.ideal, int seed = 0}) async {
  final sched = FakeScheduler();
  final net = VirtualNetwork(scheduler: sched, policy: policy, seed: seed);
  final a = VirtualSipTransport(network: net, endpoint: _ep(5000));
  final b = VirtualSipTransport(network: net, endpoint: _ep(5001));
  await a.start();
  await b.start();
  return (net: net, sched: sched, a: a, b: b);
}

void main() {
  group('VirtualSipTransport / VirtualNetwork', () {
    test('ideal network delivers exactly once after one tick', () async {
      final w = await _wire();
      final received = <InboundSipMessage>[];
      w.b.incoming.listen(received.add);

      await w.a.send(_options(5000), w.b.localEndpoint);
      // Nothing has arrived yet — delivery is scheduler-driven.
      await Future<void>.delayed(Duration.zero);
      expect(received, isEmpty);

      w.sched.drain();
      await Future<void>.delayed(Duration.zero);

      expect(received, hasLength(1));
      final inbound = received.single;
      expect(inbound.source, w.a.localEndpoint);
      expect(inbound.local, w.b.localEndpoint);
      expect(inbound.isRequest, isTrue);
      expect((inbound.message as SipRequest).method, 'OPTIONS');

      expect(w.net.sendCount(w.a.localEndpoint, w.b.localEndpoint), 1);
      expect(w.net.deliveredCount(w.a.localEndpoint, w.b.localEndpoint), 1);
      expect(w.net.droppedCount(w.a.localEndpoint, w.b.localEndpoint), 0);

      await w.a.close();
      await w.b.close();
    });

    test('loss=1.0 drops everything', () async {
      final w = await _wire(policy: const NetworkPolicy(loss: 1.0));
      final received = <InboundSipMessage>[];
      w.b.incoming.listen(received.add);

      for (var i = 0; i < 10; i++) {
        await w.a.send(_options(5000 + i), w.b.localEndpoint);
      }
      w.sched.drain();
      await Future<void>.delayed(Duration.zero);

      expect(received, isEmpty);
      expect(w.net.sendCount(w.a.localEndpoint, w.b.localEndpoint), 10);
      expect(w.net.deliveredCount(w.a.localEndpoint, w.b.localEndpoint), 0);
      expect(w.net.droppedCount(w.a.localEndpoint, w.b.localEndpoint), 10);

      await w.a.close();
      await w.b.close();
    });

    test('loss=0.5 with fixed seed is deterministic', () async {
      Future<int> run() async {
        final w = await _wire(policy: const NetworkPolicy(loss: 0.5), seed: 42);
        final received = <InboundSipMessage>[];
        w.b.incoming.listen(received.add);
        for (var i = 0; i < 200; i++) {
          await w.a.send(_options(5000 + i), w.b.localEndpoint);
        }
        w.sched.drain();
        await Future<void>.delayed(Duration.zero);
        final n = received.length;
        await w.a.close();
        await w.b.close();
        return n;
      }

      final a = await run();
      final b = await run();
      expect(a, b, reason: 'same seed must yield same delivery count');
      // Sanity: with 200 trials and loss=0.5, count should be far from 0/200.
      expect(a, greaterThan(50));
      expect(a, lessThan(150));
    });

    test('latency advances via the shared scheduler', () async {
      final w = await _wire(
        policy: const NetworkPolicy(
          minLatency: Duration(milliseconds: 100),
          maxLatency: Duration(milliseconds: 100),
        ),
      );
      final received = <InboundSipMessage>[];
      w.b.incoming.listen(received.add);

      await w.a.send(_options(5000), w.b.localEndpoint);

      w.sched.advance(const Duration(milliseconds: 99));
      await Future<void>.delayed(Duration.zero);
      expect(received, isEmpty, reason: 'not yet due');

      w.sched.advance(const Duration(milliseconds: 1));
      await Future<void>.delayed(Duration.zero);
      expect(received, hasLength(1));

      await w.a.close();
      await w.b.close();
    });

    test(
      'latency window reorders packets within a single (src,dst) pair',
      () async {
        // Wide latency window + fixed seed → at least one out-of-order pair.
        final w = await _wire(
          policy: const NetworkPolicy(
            minLatency: Duration(milliseconds: 1),
            maxLatency: Duration(milliseconds: 100),
          ),
          seed: 1,
        );
        final received = <int>[];
        w.b.incoming.listen((m) {
          final cseq = m.message.firstHeader('cseq');
          received.add(int.parse(cseq!.value().trim().split(' ').first));
        });

        // Send 20 packets numbered 1..20 (CSeq carries the sequence).
        for (var i = 1; i <= 20; i++) {
          final body =
              'OPTIONS sip:b@x SIP/2.0\r\n'
              'Via: SIP/2.0/UDP h:5000;branch=z9hG4bK-$i\r\n'
              'Max-Forwards: 70\r\n'
              'From: <sip:a@x>;tag=t\r\n'
              'To: <sip:b@x>\r\n'
              'Call-ID: cid@x\r\n'
              'CSeq: $i OPTIONS\r\n'
              'Content-Length: 0\r\n'
              '\r\n';
          await w.a.send(utf8.encode(body), w.b.localEndpoint);
        }

        w.sched.drain();
        await Future<void>.delayed(Duration.zero);

        expect(received, hasLength(20));
        // Must be a permutation of 1..20.
        expect(received.toSet(), equals({for (var i = 1; i <= 20; i++) i}));
        // But NOT in order — that's the whole point of the wider window.
        final inOrder = [for (var i = 1; i <= 20; i++) i];
        expect(
          received,
          isNot(equals(inOrder)),
          reason: 'wide latency window should reorder under seed=1',
        );

        await w.a.close();
        await w.b.close();
      },
    );

    test('zero-jitter latency preserves FIFO', () async {
      final w = await _wire(
        policy: const NetworkPolicy(
          minLatency: Duration(milliseconds: 5),
          maxLatency: Duration(milliseconds: 5),
        ),
        seed: 7,
      );
      final received = <int>[];
      w.b.incoming.listen((m) {
        final cseq = m.message.firstHeader('cseq');
        received.add(int.parse(cseq!.value().trim().split(' ').first));
      });

      for (var i = 1; i <= 10; i++) {
        final body =
            'OPTIONS sip:b@x SIP/2.0\r\n'
            'Via: SIP/2.0/UDP h:5000;branch=z9hG4bK-$i\r\n'
            'Max-Forwards: 70\r\n'
            'From: <sip:a@x>;tag=t\r\n'
            'To: <sip:b@x>\r\n'
            'Call-ID: cid@x\r\n'
            'CSeq: $i OPTIONS\r\n'
            'Content-Length: 0\r\n'
            '\r\n';
        await w.a.send(utf8.encode(body), w.b.localEndpoint);
      }

      w.sched.drain();
      await Future<void>.delayed(Duration.zero);

      expect(received, equals([for (var i = 1; i <= 10; i++) i]));
      await w.a.close();
      await w.b.close();
    });

    test('dupRate=1.0 delivers exactly two copies of every packet', () async {
      final w = await _wire(policy: const NetworkPolicy(dupRate: 1.0));
      final received = <InboundSipMessage>[];
      w.b.incoming.listen(received.add);

      await w.a.send(_options(5000), w.b.localEndpoint);
      w.sched.drain();
      await Future<void>.delayed(Duration.zero);

      expect(received, hasLength(2));
      expect(w.net.deliveredCount(w.a.localEndpoint, w.b.localEndpoint), 2);
      await w.a.close();
      await w.b.close();
    });

    test('packets over MTU are dropped on send', () async {
      final w = await _wire(policy: const NetworkPolicy(mtu: 100));
      final received = <InboundSipMessage>[];
      final parseErrors = <TransportEvent>[];
      w.b.incoming.listen(received.add);
      w.b.events.listen(parseErrors.add);

      await w.a.send(_options(5000), w.b.localEndpoint); // >100 bytes
      w.sched.drain();
      await Future<void>.delayed(Duration.zero);

      expect(received, isEmpty);
      expect(parseErrors, isEmpty); // dropped, not parse-failed
      expect(w.net.droppedCount(w.a.localEndpoint, w.b.localEndpoint), 1);
      await w.a.close();
      await w.b.close();
    });

    test('sends to an unbound endpoint are black-holed (no error)', () async {
      final w = await _wire();
      final received = <InboundSipMessage>[];
      w.b.incoming.listen(received.add);

      final ghost = _ep(9999);
      await w.a.send(_options(5000), ghost);
      w.sched.drain();
      await Future<void>.delayed(Duration.zero);

      expect(received, isEmpty);
      expect(w.net.droppedCount(w.a.localEndpoint, ghost), 1);
      await w.a.close();
      await w.b.close();
    });

    test('malformed bytes surface as TransportParseError, not throw', () async {
      final w = await _wire();
      final errs = <TransportEvent>[];
      w.b.events.listen(errs.add);

      await w.a.send(utf8.encode('this is not SIP'), w.b.localEndpoint);
      w.sched.drain();
      await Future<void>.delayed(Duration.zero);

      expect(errs, hasLength(1));
      expect(errs.single, isA<TransportParseError>());
      await w.a.close();
      await w.b.close();
    });

    test('double-bind on same endpoint throws', () async {
      final sched = FakeScheduler();
      final net = VirtualNetwork(scheduler: sched);
      final a = VirtualSipTransport(network: net, endpoint: _ep(5000));
      final b = VirtualSipTransport(network: net, endpoint: _ep(5000));
      await a.start();
      expect(b.start, throwsStateError);
      await a.close();
    });
  });
}
