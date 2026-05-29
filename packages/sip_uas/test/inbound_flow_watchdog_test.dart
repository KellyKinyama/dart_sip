import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uas/sip_uas.dart';
import 'package:test/test.dart';

Future<TcpSipTransport> _bind() async {
  final t = TcpSipTransport(
    bindAddress: InternetAddress.loopbackIPv4,
    bindPort: 0,
  );
  await t.start();
  return t;
}

String _options({required int port}) =>
    'OPTIONS sip:server@127.0.0.1:$port SIP/2.0\r\n'
    'Via: SIP/2.0/TCP 127.0.0.1:$port;branch=z9hG4bKwatch-1\r\n'
    'Max-Forwards: 70\r\n'
    'From: <sip:probe@127.0.0.1>;tag=probe-1\r\n'
    'To: <sip:server@127.0.0.1:$port>\r\n'
    'Call-ID: watch-1\r\n'
    'CSeq: 1 OPTIONS\r\n'
    'Content-Length: 0\r\n\r\n';

Future<void> _pump([int n = 8]) async {
  for (var i = 0; i < n; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  group('InboundFlowWatchdog', () {
    test(
      'drops pooled inbound flow once it goes silent past idleTimeout',
      () async {
        final server = await _bind();
        final client = await _bind();
        addTearDown(() async {
          await client.close();
          await server.close();
        });

        // Drain server.incoming so the source-endpoint gets recorded.
        final received = <Endpoint>[];
        server.incoming.listen((m) => received.add(m.source));

        // Virtual clock + tick source so the test is hermetic.
        var now = DateTime(2026, 1, 1);
        DateTime clock() => now;
        final ticks = StreamController<void>.broadcast();
        addTearDown(ticks.close);

        final watchdog = InboundFlowWatchdog(
          transport: server,
          idleTimeout: const Duration(seconds: 60),
          tickSource: ticks.stream,
          clock: clock,
        )..start();
        addTearDown(watchdog.stop);

        // Client connects and sends one OPTIONS so the server pool
        // gets a real entry.
        await client.send(
          utf8.encode(_options(port: server.localEndpoint.port)),
          server.localEndpoint,
        );

        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while ((server.activeConnections == 0 || received.isEmpty) &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(server.activeConnections, 1, reason: 'inbound flow established');
        expect(received, isNotEmpty);
        expect(watchdog.lastSeen, hasLength(1));

        // First sweep at t+30s — under threshold, no drop.
        now = now.add(const Duration(seconds: 30));
        ticks.add(null);
        await _pump();
        expect(watchdog.flowDrops, 0);
        expect(server.activeConnections, 1);

        // Second sweep at t+90s — over threshold, drop.
        now = now.add(const Duration(seconds: 60));
        ticks.add(null);
        await _pump();
        expect(watchdog.flowDrops, 1);
        expect(watchdog.lastSeen, isEmpty);
        expect(
          server.activeConnections,
          0,
          reason: 'dropConnection tore the inbound pool entry down',
        );
      },
    );

    test('keeps the flow alive while inbound traffic continues', () async {
      final server = await _bind();
      final client = await _bind();
      addTearDown(() async {
        await client.close();
        await server.close();
      });

      server.incoming.listen((_) {
        /* drain */
      });

      var now = DateTime(2026, 1, 1);
      DateTime clock() => now;
      final ticks = StreamController<void>.broadcast();
      addTearDown(ticks.close);

      final watchdog = InboundFlowWatchdog(
        transport: server,
        idleTimeout: const Duration(seconds: 60),
        tickSource: ticks.stream,
        clock: clock,
      )..start();
      addTearDown(watchdog.stop);

      Future<void> sendOne() async {
        await client.send(
          utf8.encode(_options(port: server.localEndpoint.port)),
          server.localEndpoint,
        );
        await _pump();
      }

      await sendOne();
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while ((server.activeConnections == 0 || watchdog.lastSeen.isEmpty) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(server.activeConnections, 1);

      // t+30s — send refreshes lastSeen.
      now = now.add(const Duration(seconds: 30));
      await sendOne();
      ticks.add(null);
      await _pump();
      expect(watchdog.flowDrops, 0);

      // t+80s — only 50s since the refresh, still alive.
      now = now.add(const Duration(seconds: 50));
      ticks.add(null);
      await _pump();
      expect(watchdog.flowDrops, 0);
      expect(server.activeConnections, 1);
    });
  });
}
