import 'dart:convert';
import 'dart:io';

import 'package:sip_obs/sip_obs.dart';
import 'package:test/test.dart';

void main() {
  group('MetricsServer', () {
    test(
      'serves the registry on /metrics with the right content-type',
      () async {
        final registry = MetricsRegistry()
          ..register(Counter(name: 'served_total', help: 'served'));
        (registry.get('served_total')! as Counter).inc();

        final server = MetricsServer(registry);
        addTearDown(server.stop);
        await server.start();

        final client = HttpClient();
        addTearDown(client.close);
        final req = await client.getUrl(
          Uri.parse('http://127.0.0.1:${server.port}/metrics'),
        );
        final res = await req.close();
        expect(res.statusCode, 200);
        expect(res.headers.contentType?.toString(), contains('text/plain'));
        final body = await utf8.decoder.bind(res).join();
        expect(body, contains('served_total 1'));
      },
    );

    test('404s on unknown paths', () async {
      final server = MetricsServer(MetricsRegistry());
      addTearDown(server.stop);
      await server.start();

      final client = HttpClient();
      addTearDown(client.close);
      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/nope'),
      );
      final res = await req.close();
      expect(res.statusCode, 404);
      await res.drain<void>();
    });

    test('refuses double-start', () async {
      final server = MetricsServer(MetricsRegistry());
      addTearDown(server.stop);
      await server.start();
      expect(server.start, throwsStateError);
    });
  });
}
