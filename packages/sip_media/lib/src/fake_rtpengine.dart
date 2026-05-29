import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'client.dart';
import 'models.dart';

/// In-process [RtpengineTransport] for tests. Hands every
/// [RtpengineRequest] to a user-supplied [handler] callback so the
/// test can decide the response (or throw to simulate transport
/// failure). No socket is bound.
final class FakeRtpengineTransport implements RtpengineTransport {
  FakeRtpengineTransport(this.handler);

  /// Synchronous-or-async response builder. Tests typically pattern
  /// match on `req.method` + `req.path`.
  final FutureOr<RtpengineResponse> Function(RtpengineRequest req) handler;

  /// Every request the client has issued, in order. Useful for
  /// assertions like "BYE was DELETE'd exactly twice".
  final List<RtpengineRequest> requests = [];

  @override
  Future<RtpengineResponse> request(RtpengineRequest req) async {
    requests.add(req);
    return handler(req);
  }

  @override
  Future<void> close() async {}
}

/// Helper for building a JSON response without spelling out the
/// envelope byte-by-byte in every test.
RtpengineResponse jsonResponse(
  Map<String, Object?> body, {
  int statusCode = 200,
}) {
  return RtpengineResponse(
    statusCode: statusCode,
    bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
  );
}

/// Helper that mimics the engine's `{"error": "..."}` envelope.
RtpengineResponse errorResponse(int statusCode, String message) {
  return jsonResponse({'error': message}, statusCode: statusCode);
}

/// A minimal in-memory implementation of the rtpengine_dart REST
/// surface, suitable for end-to-end tests of code that drives
/// [RtpengineClient]. Behavior is deliberately rtpengine_dart-shaped
/// (idempotent DELETE, same-`fromTag` returns the same SDP, etc.)
/// but the SDP rewrite is a no-op echo — this is a control-plane
/// fake, not a media engine.
final class FakeRtpengine {
  FakeRtpengine();

  final Map<String, _FakeCall> _calls = {};

  /// Bind onto a [FakeRtpengineTransport] handler.
  FutureOr<RtpengineResponse> handle(RtpengineRequest req) {
    final segs = req.path.split('/').where((s) => s.isNotEmpty).toList();

    if (segs.isEmpty) return errorResponse(404, 'Not Found');

    if (segs.length == 1 && segs[0] == 'ping' && req.method == 'GET') {
      return RtpengineResponse(
        statusCode: 200,
        bodyBytes: Uint8List.fromList(utf8.encode('pong')),
      );
    }
    if (segs.length == 1 && segs[0] == 'stats' && req.method == 'GET') {
      return jsonResponse({'calls': _calls.length});
    }
    if (segs.length == 1 && segs[0] == 'calls' && req.method == 'GET') {
      return jsonResponse({'calls': _calls.keys.toList()});
    }

    if (segs.length >= 2 && segs[0] == 'calls') {
      final callId = Uri.decodeComponent(segs[1]);

      if (segs.length == 2 && req.method == 'GET') {
        final c = _calls[callId];
        if (c == null) return errorResponse(404, 'Unknown call');
        return jsonResponse(c.toJson(callId));
      }

      if (segs.length == 2 && req.method == 'DELETE') {
        final removed = _calls.remove(callId);
        return jsonResponse({
          'deleted': removed == null ? <String>[] : [callId],
        });
      }

      if (segs.length == 3 && req.method == 'POST') {
        switch (segs[2]) {
          case 'offer':
            return _handleOffer(callId, req);
          case 'answer':
            return _handleAnswer(callId, req);
          case 'dtmf':
            return jsonResponse({'ok': true});
          case 'recording':
            return errorResponse(400, 'recording subcommand required');
        }
      }

      if (segs.length == 4 && req.method == 'POST' && segs[2] == 'recording') {
        if (segs[3] == 'start' || segs[3] == 'stop') {
          return jsonResponse({'ok': true});
        }
      }

      if (segs.length == 5 && req.method == 'POST' && segs[2] == 'legs') {
        if (segs[4] == 'block' || segs[4] == 'unblock') {
          return errorResponse(400, 'block/unblock requires {dtmf|media}');
        }
      }

      if (segs.length == 6 && req.method == 'POST' && segs[2] == 'legs') {
        final tag = Uri.decodeComponent(segs[3]);
        final action = segs[4];
        final kind = segs[5];
        final c = _calls[callId];
        if (c == null) return errorResponse(404, 'Unknown call');
        if (!c.legs.containsKey(tag)) {
          return errorResponse(404, 'Unknown leg');
        }
        if ((action != 'block' && action != 'unblock') ||
            (kind != 'dtmf' && kind != 'media')) {
          return errorResponse(400, 'bad path');
        }
        return jsonResponse({'ok': true});
      }
    }

    return errorResponse(404, 'Not Found');
  }

  RtpengineResponse _handleOffer(String callId, RtpengineRequest req) {
    final body = req.body ?? const <String, Object?>{};
    final fromTag = body['fromTag'] as String?;
    final sdp = body['sdp'] as String?;
    if (fromTag == null || sdp == null) {
      return errorResponse(400, 'fromTag and sdp are required');
    }
    final call = _calls.putIfAbsent(callId, _FakeCall.new);
    final existing = call.legs[fromTag];
    if (existing != null) {
      return jsonResponse({'sdp': existing.sdp});
    }
    call.legs[fromTag] = _FakeLeg(sdp: sdp);
    return jsonResponse({'sdp': sdp});
  }

  RtpengineResponse _handleAnswer(String callId, RtpengineRequest req) {
    final body = req.body ?? const <String, Object?>{};
    final toTag = body['toTag'] as String?;
    final sdp = body['sdp'] as String?;
    if (toTag == null || sdp == null) {
      return errorResponse(400, 'toTag and sdp are required');
    }
    final call = _calls[callId];
    if (call == null) return errorResponse(404, 'Unknown call');
    call.legs.putIfAbsent(toTag, () => _FakeLeg(sdp: sdp));
    return jsonResponse({'sdp': sdp});
  }

  int get callCount => _calls.length;
}

class _FakeCall {
  final Map<String, _FakeLeg> legs = {};

  Map<String, Object?> toJson(String callId) => {
    'callId': callId,
    'legStats': {
      for (final e in legs.entries)
        e.key: {
          'packetsIn': e.value.packetsIn,
          'packetsOut': e.value.packetsOut,
          'packetsDropped': 0,
          'bytesIn': 0,
          'bytesOut': 0,
          'srtp': false,
          'dtls': false,
          'ice': false,
        },
    },
  };
}

class _FakeLeg {
  _FakeLeg({required this.sdp});
  final String sdp;
  final int packetsIn = 0;
  final int packetsOut = 0;
}
