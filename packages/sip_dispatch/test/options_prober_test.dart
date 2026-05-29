import 'dart:io';

import 'package:sip_dispatch/sip_dispatch.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

Endpoint _ep(int port) => Endpoint(
  address: InternetAddress('127.0.0.1'),
  port: port,
  protocol: TransportProtocol.udp,
);

final class _ImmediateScheduler implements Scheduler {
  @override
  ScheduledTask schedule(Duration delay, void Function() callback) {
    return _NoopTask();
  }
}

final class _NoopTask implements ScheduledTask {
  @override
  void cancel() {}
  @override
  bool get isCancelled => true;
}

void main() {
  group('OptionsProber', () {
    test('marks destination unhealthy after N consecutive failures', () async {
      final d = Destination(endpoint: _ep(5060));
      final prober = OptionsProber(
        destinations: [d],
        scheduler: _ImmediateScheduler(),
        probe: (_) async => ProbeResult.failure,
        failureThreshold: 3,
      );
      await prober.probeOnce();
      expect(d.healthy, isTrue, reason: '1 failure: still healthy');
      await prober.probeOnce();
      expect(d.healthy, isTrue, reason: '2 failures: still healthy');
      await prober.probeOnce();
      expect(d.healthy, isFalse, reason: '3 failures: down');
    });

    test('one success brings it back (default successThreshold=1)', () async {
      final d = Destination(endpoint: _ep(5060), healthy: false);
      var nextResult = ProbeResult.failure;
      final prober = OptionsProber(
        destinations: [d],
        scheduler: _ImmediateScheduler(),
        probe: (_) async => nextResult,
      );
      await prober.probeOnce();
      expect(d.healthy, isFalse);
      nextResult = ProbeResult.success;
      await prober.probeOnce();
      expect(d.healthy, isTrue);
    });

    test('thrown exceptions count as failures', () async {
      final d = Destination(endpoint: _ep(5060));
      final prober = OptionsProber(
        destinations: [d],
        scheduler: _ImmediateScheduler(),
        probe: (_) async => throw const SocketException('down'),
        failureThreshold: 2,
      );
      await prober.probeOnce();
      await prober.probeOnce();
      expect(d.healthy, isFalse);
    });

    test('success resets failure run-length', () async {
      final d = Destination(endpoint: _ep(5060));
      var i = 0;
      // pattern: fail, fail, success, fail, fail
      final results = <ProbeResult>[
        ProbeResult.failure,
        ProbeResult.failure,
        ProbeResult.success,
        ProbeResult.failure,
        ProbeResult.failure,
      ];
      final prober = OptionsProber(
        destinations: [d],
        scheduler: _ImmediateScheduler(),
        probe: (_) async => results[i++],
        failureThreshold: 3,
      );
      for (var k = 0; k < results.length; k++) {
        await prober.probeOnce();
      }
      expect(
        d.healthy,
        isTrue,
        reason: 'success in the middle resets the fail counter',
      );
    });

    test('start/stop is idempotent and does not throw', () {
      final d = Destination(endpoint: _ep(5060));
      final prober = OptionsProber(
        destinations: [d],
        scheduler: _ImmediateScheduler(),
        probe: (_) async => ProbeResult.success,
      );
      prober.start();
      prober.start();
      prober.stop();
      prober.stop();
    });
  });
}
