import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'models.dart';

/// Abstraction over "issue one rtpengine_dart REST call". The HTTP
/// implementation lives in [HttpRtpengineTransport]; tests use
/// [FakeRtpengineTransport] (in `test/fake_rtpengine.dart`).
abstract interface class RtpengineTransport {
  Future<RtpengineResponse> request(RtpengineRequest req);

  Future<void> close();
}

/// `dart:io` HttpClient implementation. Single base URI, single
/// bearer token, single request timeout.
final class HttpRtpengineTransport implements RtpengineTransport {
  HttpRtpengineTransport({
    required this.baseUri,
    this.authToken,
    this.timeout = const Duration(seconds: 5),
    HttpClient? client,
  }) : _client = client ?? HttpClient() {
    if (!baseUri.isAbsolute) {
      throw ArgumentError.value(baseUri, 'baseUri', 'must be absolute');
    }
  }

  final Uri baseUri;
  final String? authToken;
  final Duration timeout;
  final HttpClient _client;

  @override
  Future<RtpengineResponse> request(RtpengineRequest req) async {
    final target = baseUri.replace(path: _joinPath(baseUri.path, req.path));
    final http = await _client.openUrl(req.method, target).timeout(timeout);

    http.headers.set(HttpHeaders.acceptHeader, 'application/json');
    if (authToken != null) {
      http.headers.set(HttpHeaders.authorizationHeader, 'Bearer $authToken');
    }

    final encoded = req.encodedBody();
    if (encoded != null) {
      http.headers.contentType = ContentType.json;
      http.headers.contentLength = encoded.length;
      http.add(encoded);
    }

    final resp = await http.close().timeout(timeout);
    final builder = BytesBuilder(copy: false);
    await for (final chunk in resp) {
      builder.add(chunk);
    }
    return RtpengineResponse(
      statusCode: resp.statusCode,
      bodyBytes: builder.toBytes(),
    );
  }

  @override
  Future<void> close() async {
    _client.close(force: false);
  }

  static String _joinPath(String basePath, String subPath) {
    final left = basePath.endsWith('/')
        ? basePath.substring(0, basePath.length - 1)
        : basePath;
    final right = subPath.startsWith('/') ? subPath : '/$subPath';
    return '$left$right';
  }
}

/// Typed client for the rtpengine_dart REST surface. Owns a
/// [RtpengineTransport] and serialises domain calls into
/// [RtpengineRequest] / [RtpengineResponse] round-trips.
final class RtpengineClient {
  RtpengineClient({required this.transport});

  /// Convenience constructor that wires an [HttpRtpengineTransport].
  factory RtpengineClient.http({
    required Uri baseUri,
    String? authToken,
    Duration timeout = const Duration(seconds: 5),
  }) => RtpengineClient(
    transport: HttpRtpengineTransport(
      baseUri: baseUri,
      authToken: authToken,
      timeout: timeout,
    ),
  );

  final RtpengineTransport transport;

  Future<void> close() => transport.close();

  // ---- read-only --------------------------------------------------

  Future<String> ping() async {
    final r = await _request(
      const RtpengineRequest(method: 'GET', path: '/ping'),
    );
    return r.bodyAsString();
  }

  Future<Map<String, Object?>> stats() async {
    final r = await _request(
      const RtpengineRequest(method: 'GET', path: '/stats'),
    );
    return r.decodeJson() ?? const {};
  }

  Future<List<String>> listCalls() async {
    final r = await _request(
      const RtpengineRequest(method: 'GET', path: '/calls'),
    );
    final j = r.decodeJson();
    final raw = (j?['calls'] as List?) ?? const [];
    return raw.cast<Object?>().map((e) => e! as String).toList(growable: false);
  }

  Future<CallDetail> getCall(String callId) async {
    final r = await _request(
      RtpengineRequest(
        method: 'GET',
        path: '/calls/${Uri.encodeComponent(callId)}',
      ),
    );
    return CallDetail.fromJson(r.decodeJson() ?? const {});
  }

  // ---- offer / answer / delete ------------------------------------

  Future<OfferAnswerResponse> offer(OfferRequest req) async {
    final r = await _request(
      RtpengineRequest(
        method: 'POST',
        path: '/calls/${Uri.encodeComponent(req.callId)}/offer',
        body: req.toBodyJson(),
      ),
    );
    return OfferAnswerResponse.fromJson(r.decodeJson() ?? const {});
  }

  Future<OfferAnswerResponse> answer(AnswerRequest req) async {
    final r = await _request(
      RtpengineRequest(
        method: 'POST',
        path: '/calls/${Uri.encodeComponent(req.callId)}/answer',
        body: req.toBodyJson(),
      ),
    );
    return OfferAnswerResponse.fromJson(r.decodeJson() ?? const {});
  }

  /// Tear down a whole call or a specific leg. Idempotent on the
  /// engine side — a re-DELETE returns [DeleteResult.wasNoop] `true`
  /// without throwing.
  Future<DeleteResult> deleteCall(
    String callId, {
    String? tag,
    String? fromTag,
    String? toTag,
  }) async {
    final body = <String, Object?>{
      if (tag != null) 'tag': tag,
      if (fromTag != null) 'fromTag': fromTag,
      if (toTag != null) 'toTag': toTag,
    };
    final r = await _request(
      RtpengineRequest(
        method: 'DELETE',
        path: '/calls/${Uri.encodeComponent(callId)}',
        body: body.isEmpty ? null : body,
      ),
    );
    return DeleteResult.fromJson(r.decodeJson() ?? const {});
  }

  // ---- per-leg controls -------------------------------------------

  Future<void> blockDtmf({required String callId, required String tag}) =>
      _legCommand(callId, tag, 'block', 'dtmf');

  Future<void> unblockDtmf({required String callId, required String tag}) =>
      _legCommand(callId, tag, 'unblock', 'dtmf');

  Future<void> blockMedia({required String callId, required String tag}) =>
      _legCommand(callId, tag, 'block', 'media');

  Future<void> unblockMedia({required String callId, required String tag}) =>
      _legCommand(callId, tag, 'unblock', 'media');

  Future<void> _legCommand(
    String callId,
    String tag,
    String action,
    String kind,
  ) async {
    await _request(
      RtpengineRequest(
        method: 'POST',
        path:
            '/calls/${Uri.encodeComponent(callId)}'
            '/legs/${Uri.encodeComponent(tag)}'
            '/$action/$kind',
      ),
    );
  }

  // ---- recording / dtmf -------------------------------------------

  Future<void> startRecording(String callId) async {
    await _request(
      RtpengineRequest(
        method: 'POST',
        path: '/calls/${Uri.encodeComponent(callId)}/recording/start',
      ),
    );
  }

  Future<void> stopRecording(String callId) async {
    await _request(
      RtpengineRequest(
        method: 'POST',
        path: '/calls/${Uri.encodeComponent(callId)}/recording/stop',
      ),
    );
  }

  Future<void> injectDtmf(String callId, DtmfRequest req) async {
    await _request(
      RtpengineRequest(
        method: 'POST',
        path: '/calls/${Uri.encodeComponent(callId)}/dtmf',
        body: req.toJson(),
      ),
    );
  }

  // ---- internals --------------------------------------------------

  Future<RtpengineResponse> _request(RtpengineRequest req) async {
    final r = await transport.request(req);
    if (!r.isSuccess) {
      throw RtpengineException(
        statusCode: r.statusCode,
        message: _extractError(r),
      );
    }
    return r;
  }

  static String _extractError(RtpengineResponse r) {
    final body = r.bodyAsString();
    if (body.isEmpty) return 'HTTP ${r.statusCode}';
    try {
      final j = jsonDecode(body);
      if (j is Map && j['error'] is String) return j['error'] as String;
    } on FormatException {
      // fall through
    }
    return body;
  }
}
