import 'dart:async';
import 'dart:io';

import 'events.dart';

/// `dart:io` SSE transport. One [connect] = one streaming GET to
/// `<base>/events`, with `Last-Event-ID` set when resuming. The
/// returned byte stream completes when the engine closes the
/// connection (the consumer is expected to reconnect).
final class HttpSseTransport implements SseByteSource {
  HttpSseTransport({
    required this.baseUri,
    this.authToken,
    this.connectTimeout = const Duration(seconds: 10),
    HttpClient? client,
  }) : _client = client ?? HttpClient() {
    if (!baseUri.isAbsolute) {
      throw ArgumentError.value(baseUri, 'baseUri', 'must be absolute');
    }
  }

  final Uri baseUri;
  final String? authToken;
  final Duration connectTimeout;
  final HttpClient _client;

  HttpClientResponse? _inFlightResponse;

  @override
  Stream<List<int>> connect({String? lastEventId}) {
    final controller = StreamController<List<int>>();
    StreamSubscription<List<int>>? sub;

    Future<void> doRequest() async {
      try {
        final target = baseUri.replace(
          path: _joinPath(baseUri.path, '/events'),
        );
        final req = await _client
            .openUrl('GET', target)
            .timeout(connectTimeout);
        req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
        req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
        if (authToken != null) {
          req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $authToken');
        }
        if (lastEventId != null) {
          req.headers.set('Last-Event-ID', lastEventId);
        }

        final resp = await req.close().timeout(connectTimeout);
        _inFlightResponse = resp;
        if (resp.statusCode != 200) {
          controller.addError(
            StateError('SSE GET /events returned ${resp.statusCode}'),
          );
          await controller.close();
          return;
        }

        sub = resp.listen(
          controller.add,
          onError: controller.addError,
          onDone: controller.close,
          cancelOnError: false,
        );
      } on Object catch (e, st) {
        controller.addError(e, st);
        await controller.close();
      }
    }

    controller
      ..onListen = doRequest
      ..onCancel = () async {
        await sub?.cancel();
        await _abortInflight();
      };

    return controller.stream;
  }

  @override
  Future<void> close() async {
    await _abortInflight();
    _client.close(force: false);
  }

  Future<void> _abortInflight() async {
    try {
      _inFlightResponse?.detachSocket().then((s) => s.destroy()).ignore();
    } on StateError {
      // Already detached / never attached.
    }
    _inFlightResponse = null;
  }

  static String _joinPath(String basePath, String subPath) {
    final left = basePath.endsWith('/')
        ? basePath.substring(0, basePath.length - 1)
        : basePath;
    final right = subPath.startsWith('/') ? subPath : '/$subPath';
    return '$left$right';
  }
}
