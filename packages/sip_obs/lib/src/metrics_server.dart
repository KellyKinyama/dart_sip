import 'dart:async';
import 'dart:io';

import 'metrics.dart';

/// Tiny HTTP server that exposes [registry] at `GET <path>` in the
/// Prometheus text exposition format. Built on `dart:io` `HttpServer`,
/// zero external deps. Suitable for production scraping at low
/// cardinalities; for very high request rates, front it with a real
/// reverse proxy.
final class MetricsServer {
  MetricsServer(this.registry, {this.path = '/metrics'});

  final MetricsRegistry registry;
  final String path;
  HttpServer? _server;

  bool get isRunning => _server != null;

  int? get port => _server?.port;

  /// Bind and start serving. [address] defaults to loopback so a
  /// caller has to opt in to remote exposure.
  Future<void> start({Object address = '127.0.0.1', int port = 0}) async {
    if (_server != null) {
      throw StateError('MetricsServer already started');
    }
    final s = await HttpServer.bind(address, port);
    _server = s;
    unawaited(_serve(s));
  }

  Future<void> _serve(HttpServer s) async {
    await for (final req in s) {
      try {
        if (req.method != 'GET' || req.uri.path != path) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          continue;
        }
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.set(
            HttpHeaders.contentTypeHeader,
            'text/plain; version=0.0.4; charset=utf-8',
          )
          ..write(registry.formatExposition());
        await req.response.close();
      } on Object {
        // Don't let a single bad request kill the loop.
        try {
          await req.response.close();
        } on Object {
          // Already closed; nothing to do.
        }
      }
    }
  }

  Future<void> stop() async {
    final s = _server;
    if (s == null) return;
    _server = null;
    await s.close(force: true);
  }
}
