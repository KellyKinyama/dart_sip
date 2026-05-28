import 'dart:async';
import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uac/sip_uac.dart';
import 'package:test/test.dart';

import '../../sip_transaction/test/fake_scheduler.dart';

final _localContact = NameAddr.parse('<sip:uac@127.0.0.1:0;transport=tcp>');

Future<void> _pump([int n = 8]) async {
  for (var i = 0; i < n; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  group('ManagedKeepAliveFlow', () {
    late TcpSipTransport silentServer;
    late TcpSipTransport client;
    late FakeScheduler scheduler;
    late TransactionalUacRunner runner;
    late StreamController<void> ticks;

    setUp(() async {
      // Silent peer: accepts the connection (so dial + write succeed)
      // but never replies, so each probe rides Timer F to failure.
      silentServer = TcpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      await silentServer.start();
      silentServer.incoming.listen((_) {/* swallow */});

      client = TcpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      await client.start();

      scheduler = FakeScheduler();
      runner = TransactionalUacRunner(
        transport: client,
        localContact: _localContact,
        scheduler: scheduler,
      );
      runner.start();
      ticks = StreamController<void>.broadcast();
    });

    tearDown(() async {
      await ticks.close();
      await client.close();
      await silentServer.close();
    });

    test(
      'drops the pooled connection on reaching failure threshold',
      () async {
        final peerEp = silentServer.localEndpoint;
        final flow = ManagedKeepAliveFlow(
          runner: runner,
          transport: client,
          destination: peerEp,
          targetUri: SipUri.parse(
            'sip:peer@127.0.0.1:${peerEp.port};transport=tcp',
          ),
          from: NameAddr.parse('<sip:probe@127.0.0.1>'),
          failureThreshold: 2,
          tickSource: ticks.stream,
        )..start();
        addTearDown(flow.stop);

        // Probe 1 → dial, write, no reply, Timer F.
        ticks.add(null);
        // Wait for the dial + write to land so the pool entry is real.
        final deadline =
            DateTime.now().add(const Duration(seconds: 2));
        while (client.activeConnections == 0 &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(client.activeConnections, 1, reason: 'probe opened the flow');

        scheduler.advance(const Duration(seconds: 64));
        await _pump();
        expect(flow.pinger.consecutiveFailures, 1);
        expect(flow.flowDrops, 0,
            reason: 'one failure is below the threshold');

        // Probe 2 → also fails. Threshold reached → drop the flow.
        ticks.add(null);
        await _pump();
        scheduler.advance(const Duration(seconds: 64));
        await _pump();

        expect(flow.pinger.consecutiveFailures, 2);
        expect(flow.recovery.recoveryCount, 1);
        expect(flow.flowDrops, 1);
        expect(client.activeConnections, 0,
            reason: 'dropConnection tore the pooled entry down');
      },
    );
  });
}
