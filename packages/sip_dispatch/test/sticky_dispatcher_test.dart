import 'dart:io';
import 'dart:math';

import 'package:sip_dispatch/sip_dispatch.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

final class _FakeClock implements Clock {
  DateTime t = DateTime.utc(2025, 1, 1);
  @override
  DateTime now() => t;
}

Endpoint _ep(int port) => Endpoint(
  address: InternetAddress('127.0.0.1'),
  port: port,
  protocol: TransportProtocol.udp,
);

void main() {
  group('StickyDispatcher', () {
    test('returns the same destination for the same Call-ID', () {
      final dests = [
        Destination(endpoint: _ep(5060)),
        Destination(endpoint: _ep(5061)),
        Destination(endpoint: _ep(5062)),
      ];
      final sticky = StickyDispatcher(
        picker: WeightedPicker(dests),
        clock: _FakeClock(),
      );
      final rng = Random(7);
      final first = sticky.dispatch('call-A', rng)!;
      for (var i = 0; i < 20; i++) {
        expect(sticky.dispatch('call-A', rng), same(first));
      }
    });

    test('different Call-IDs may land on different destinations', () {
      final dests = [
        Destination(endpoint: _ep(5060)),
        Destination(endpoint: _ep(5061)),
      ];
      final sticky = StickyDispatcher(
        picker: WeightedPicker(dests),
        clock: _FakeClock(),
      );
      final seen = <Destination>{};
      for (var i = 0; i < 50; i++) {
        final d = sticky.dispatch('call-$i', Random(i))!;
        seen.add(d);
      }
      expect(seen.length, greaterThan(1));
    });

    test('evicts after TTL and reselects', () {
      final clock = _FakeClock();
      final a = Destination(endpoint: _ep(5060));
      final sticky = StickyDispatcher(
        picker: WeightedPicker([a]),
        clock: clock,
        ttl: const Duration(seconds: 30),
      );
      sticky.dispatch('c', Random(0));
      expect(sticky.size, 1);
      clock.t = clock.t.add(const Duration(seconds: 31));
      sticky.dispatch('c', Random(0));
      expect(sticky.size, 1, reason: 'rebinding still leaves one entry');
    });

    test('reselects when bound destination becomes unhealthy', () {
      final a = Destination(endpoint: _ep(5060));
      final b = Destination(endpoint: _ep(5061));
      final sticky = StickyDispatcher(
        picker: WeightedPicker([a, b]),
        clock: _FakeClock(),
      );
      // Force pick on `a`.
      a.healthy = true;
      b.healthy = false;
      final first = sticky.dispatch('c', Random(0));
      expect(first, same(a));
      // Now `a` dies, `b` recovers.
      a.healthy = false;
      b.healthy = true;
      expect(sticky.dispatch('c', Random(0)), same(b));
    });

    test('forget() drops the binding', () {
      final a = Destination(endpoint: _ep(5060));
      final sticky = StickyDispatcher(
        picker: WeightedPicker([a]),
        clock: _FakeClock(),
      );
      sticky.dispatch('c', Random(0));
      expect(sticky.size, 1);
      sticky.forget('c');
      expect(sticky.size, 0);
    });
  });
}
