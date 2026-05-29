import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Flags passed to `POST /calls/{id}/offer` and `/answer`.
///
/// Mirrors the rtpengine_dart `OfferAnswerFlags` shape. All fields
/// optional; the engine fills sensible defaults for whatever isn't
/// supplied.
@immutable
final class OfferAnswerFlags {
  const OfferAnswerFlags({
    this.replaceOrigin,
    this.replaceSessionConnection,
    this.iceLite,
    this.rtcpMux,
    this.transportProtocol,
    this.addressFamily,
    this.label,
  });

  /// Rewrite the SDP `o=` line to point at the engine.
  final bool? replaceOrigin;

  /// Rewrite the session-level `c=` line. Per-media `c=` lines are
  /// always rewritten when the engine allocates a leg.
  final bool? replaceSessionConnection;

  /// Advertise `a=ice-lite` and answer STUN binding requests on the
  /// engine's leg socket.
  final bool? iceLite;

  /// Force `a=rtcp-mux` on the rewritten media.
  final bool? rtcpMux;

  /// One of `RTP/AVP`, `RTP/SAVP`, `RTP/AVPF`, `RTP/SAVPF`,
  /// `UDP/TLS/RTP/SAVPF`. The engine performs the matching SDP
  /// surgery (`a=fingerprint`, `a=setup`, `a=crypto`, `a=rtcp-fb`).
  final String? transportProtocol;

  /// `IP4` or `IP6`. Rewrites `c=` and `o=` net/addr types.
  final String? addressFamily;

  /// Free-form tag for tracing; echoed back in stats.
  final String? label;

  Map<String, Object?> toJson() => {
    if (replaceOrigin != null) 'replaceOrigin': replaceOrigin,
    if (replaceSessionConnection != null)
      'replaceSessionConnection': replaceSessionConnection,
    if (iceLite != null) 'iceLite': iceLite,
    if (rtcpMux != null) 'rtcpMux': rtcpMux,
    if (transportProtocol != null) 'transportProtocol': transportProtocol,
    if (addressFamily != null) 'addressFamily': addressFamily,
    if (label != null) 'label': label,
  };
}

@immutable
final class OfferRequest {
  const OfferRequest({
    required this.callId,
    required this.fromTag,
    required this.sdp,
    this.flags,
  });

  final String callId;
  final String fromTag;
  final String sdp;
  final OfferAnswerFlags? flags;

  Map<String, Object?> toBodyJson() => {
    'fromTag': fromTag,
    'sdp': sdp,
    if (flags != null) 'flags': flags!.toJson(),
  };
}

@immutable
final class AnswerRequest {
  const AnswerRequest({
    required this.callId,
    required this.fromTag,
    required this.toTag,
    required this.sdp,
    this.flags,
  });

  final String callId;
  final String fromTag;
  final String toTag;
  final String sdp;
  final OfferAnswerFlags? flags;

  Map<String, Object?> toBodyJson() => {
    'fromTag': fromTag,
    'toTag': toTag,
    'sdp': sdp,
    if (flags != null) 'flags': flags!.toJson(),
  };
}

@immutable
final class OfferAnswerResponse {
  const OfferAnswerResponse({required this.sdp});
  final String sdp;

  factory OfferAnswerResponse.fromJson(Map<String, Object?> j) =>
      OfferAnswerResponse(sdp: j['sdp']! as String);
}

/// Idempotent DELETE response.
@immutable
final class DeleteResult {
  const DeleteResult({required this.deleted});
  final List<String> deleted;

  factory DeleteResult.fromJson(Map<String, Object?> j) => DeleteResult(
    deleted: ((j['deleted'] as List?) ?? const [])
        .cast<Object?>()
        .map((e) => e! as String)
        .toList(growable: false),
  );

  /// `true` when the engine reported no rows touched — either the
  /// call was unknown or already torn down. SIP front-ends can use
  /// this to distinguish "BYE retransmit" from "first BYE".
  bool get wasNoop => deleted.isEmpty;
}

/// Per-leg liveness + transport snapshot returned inside
/// [CallDetail.legStats]. Mirrors rtpengine_dart's `LegStats` block.
@immutable
final class LegStats {
  const LegStats({
    required this.packetsIn,
    required this.packetsOut,
    required this.packetsDropped,
    required this.bytesIn,
    required this.bytesOut,
    this.peerAddress,
    this.peerRtpPort,
    this.peerRtcpPort,
    this.lastPacketAt,
    this.peerRelearnRejections = 0,
    this.srtp = false,
    this.dtls = false,
    this.ice = false,
  });

  final int packetsIn;
  final int packetsOut;
  final int packetsDropped;
  final int bytesIn;
  final int bytesOut;
  final String? peerAddress;
  final int? peerRtpPort;
  final int? peerRtcpPort;
  final DateTime? lastPacketAt;
  final int peerRelearnRejections;
  final bool srtp;
  final bool dtls;
  final bool ice;

  factory LegStats.fromJson(Map<String, Object?> j) => LegStats(
    packetsIn: (j['packetsIn'] as num?)?.toInt() ?? 0,
    packetsOut: (j['packetsOut'] as num?)?.toInt() ?? 0,
    packetsDropped: (j['packetsDropped'] as num?)?.toInt() ?? 0,
    bytesIn: (j['bytesIn'] as num?)?.toInt() ?? 0,
    bytesOut: (j['bytesOut'] as num?)?.toInt() ?? 0,
    peerAddress: j['peerAddress'] as String?,
    peerRtpPort: (j['peerRtpPort'] as num?)?.toInt(),
    peerRtcpPort: (j['peerRtcpPort'] as num?)?.toInt(),
    lastPacketAt: switch (j['lastPacketAt']) {
      final String s => DateTime.parse(s),
      _ => null,
    },
    peerRelearnRejections: (j['peerRelearnRejections'] as num?)?.toInt() ?? 0,
    srtp: j['srtp'] as bool? ?? false,
    dtls: j['dtls'] as bool? ?? false,
    ice: j['ice'] as bool? ?? false,
  );
}

@immutable
final class CallDetail {
  const CallDetail({
    required this.callId,
    required this.legStats,
    this.createdAt,
  });

  final String callId;
  final Map<String, LegStats> legStats;
  final DateTime? createdAt;

  factory CallDetail.fromJson(Map<String, Object?> j) {
    final raw = (j['legStats'] as Map?) ?? const {};
    final legs = <String, LegStats>{};
    raw.forEach((k, v) {
      legs[k! as String] = LegStats.fromJson((v! as Map).cast());
    });
    return CallDetail(
      callId: j['callId']! as String,
      legStats: legs,
      createdAt: switch (j['createdAt']) {
        final String s => DateTime.parse(s),
        _ => null,
      },
    );
  }
}

@immutable
final class DtmfRequest {
  const DtmfRequest({
    required this.tag,
    required this.event,
    this.durationMs = 200,
    this.volume = 10,
  });

  /// Leg tag the DTMF event is injected onto (the leg whose egress
  /// stream carries the tone).
  final String tag;

  /// `0`-`9`, `*`, `#`, `A`-`D` per RFC 4733 §3.10. Single character.
  final String event;
  final int durationMs;
  final int volume;

  Map<String, Object?> toJson() => {
    'tag': tag,
    'event': event,
    'durationMs': durationMs,
    'volume': volume,
  };
}

/// Wire-level rtpengine_dart request descriptor. The transport layer
/// is what actually serialises this to an HTTP call.
@immutable
final class RtpengineRequest {
  const RtpengineRequest({required this.method, required this.path, this.body});

  /// `GET`, `POST`, `DELETE`.
  final String method;

  /// Path beginning with `/`, e.g. `/calls/abc/offer`. The transport
  /// joins this to its configured base URI.
  final String path;

  /// JSON-encodable body for POST / DELETE; `null` for GET and for
  /// bodyless POSTs (`/legs/{tag}/block/dtmf` etc.).
  final Map<String, Object?>? body;

  Uint8List? encodedBody() =>
      body == null ? null : Uint8List.fromList(utf8.encode(jsonEncode(body)));
}

@immutable
final class RtpengineResponse {
  const RtpengineResponse({required this.statusCode, required this.bodyBytes});

  final int statusCode;
  final Uint8List bodyBytes;

  bool get isSuccess => statusCode >= 200 && statusCode < 300;

  String bodyAsString() => utf8.decode(bodyBytes, allowMalformed: true);

  Map<String, Object?>? decodeJson() {
    if (bodyBytes.isEmpty) return null;
    final raw = jsonDecode(bodyAsString());
    return raw is Map ? raw.cast<String, Object?>() : null;
  }
}

/// Raised when the engine returns a non-2xx response. The `message`
/// is the engine's `error` field if it parsed, otherwise the raw body.
final class RtpengineException implements Exception {
  RtpengineException({required this.statusCode, required this.message});
  final int statusCode;
  final String message;

  @override
  String toString() => 'RtpengineException($statusCode): $message';
}
