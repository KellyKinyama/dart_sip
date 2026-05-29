import 'dart:io';
import 'dart:math';

import 'package:sip_dispatch/sip_dispatch.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

Endpoint _ep(int port) => Endpoint(
  address: InternetAddress('127.0.0.1'),
  port: port,
  protocol: TransportProtocol.udp,
);

void main() {
  group('WeightedPicker', () {
    test('returns null when no healthy destinations', () {
      final picker = WeightedPicker([
        Destination(endpoint: _ep(5060), healthy: false),
        Destination(endpoint: _ep(5061), healthy: false),
      ]);
      expect(picker.pick(Random(1)), isNull);
    });

    test('lower priority wins outright over higher-priority weight', () {
      final low = Destination(endpoint: _ep(5060), weight: 1, priority: 0);
      final hi = Destination(endpoint: _ep(5061), weight: 1000, priority: 10);
      final picker = WeightedPicker([hi, low]);
      for (var i = 0; i < 50; i++) {
        expect(picker.pick(Random(i)), same(low));
      }
    });

    test('weight skews distribution within a priority band', () {
      final big = Destination(endpoint: _ep(5060), weight: 9);
      final small = Destination(endpoint: _ep(5061), weight: 1);
      final picker = WeightedPicker([big, small]);
      var bigHits = 0;
      const trials = 5000;
      final rng = Random(42);
      for (var i = 0; i < trials; i++) {
        if (identical(picker.pick(rng), big)) bigHits++;
      }
      // Expect roughly 90% on `big`; allow generous slack.
      expect(bigHits / trials, greaterThan(0.85));
      expect(bigHits / trials, lessThan(0.95));
    });

    test('skips unhealthy in the chosen band', () {
      final a = Destination(endpoint: _ep(5060), weight: 1, healthy: false);
      final b = Destination(endpoint: _ep(5061), weight: 1);
      final picker = WeightedPicker([a, b]);
      for (var i = 0; i < 20; i++) {
        expect(picker.pick(Random(i)), same(b));
      }
    });
  });
}
