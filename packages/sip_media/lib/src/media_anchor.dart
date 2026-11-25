import 'dart:convert';
import 'dart:typed_data';

import 'client.dart';
import 'models.dart';

/// Which side of a B2BUA dialog a body belongs to. Each phase names the
/// leg that sent the body, so the engine always learns the right peer.
enum BodyPhase {
  /// Inbound INVITE body from leg-A, being forwarded to leg-B.
  aOfferToB,

  /// 2xx answer body coming back from leg-B, going to leg-A.
  bAnswerToA,

  /// In-dialog body sent by leg-A toward leg-B: A's re-INVITE / UPDATE
  /// offer, or A's answer to one from B. Anchored as an offer from A.
  aReinviteToB,

  /// In-dialog body sent by leg-B toward leg-A: B's re-INVITE / UPDATE
  /// offer, or B's answer to one from A. Anchored as an answer from B.
  bReinviteToA,
}

/// Caller-supplied rewriter for B2BUA bodies. Returns the body that
/// will actually be placed on the outbound message. May return [body]
/// unchanged for non-SDP content-types.
typedef BodyRewriter =
    Future<Uint8List> Function(
      Uint8List body,
      String contentType,
      String callId,
      BodyPhase phase,
    );

/// Convenience wrapper around [RtpengineClient] that turns SIP body
/// forwarding into rtpengine offer/answer calls.
///
/// Defaults to a WebRTC-friendly profile (ICE-lite +
/// `UDP/TLS/RTP/SAVPF` + rtcp-mux) so a SIP leg can be bridged to a
/// WebRTC peer transparently.
final class MediaAnchor {
  MediaAnchor({required RtpengineClient client, OfferAnswerFlags? defaultFlags})
    : _client = client,
      _defaultFlags = defaultFlags ?? _webRtcDefaults;

  final RtpengineClient _client;
  final OfferAnswerFlags _defaultFlags;

  static const OfferAnswerFlags _webRtcDefaults = OfferAnswerFlags(
    iceLite: true,
    rtcpMux: true,
    transportProtocol: 'UDP/TLS/RTP/SAVPF',
    replaceOrigin: true,
    replaceSessionConnection: true,
  );

  /// Send an offer to the engine, return the rewritten SDP. The
  /// engine treats a re-offer for the same `(callId, fromTag)` as
  /// idempotent — safe to call on retransmits.
  Future<Uint8List> anchorOffer({
    required String callId,
    required String fromTag,
    required Uint8List sdp,
    OfferAnswerFlags? flags,
  }) async {
    final res = await _client.offer(
      OfferRequest(
        callId: callId,
        fromTag: fromTag,
        sdp: utf8.decode(sdp),
        flags: flags ?? _defaultFlags,
      ),
    );
    return Uint8List.fromList(utf8.encode(res.sdp));
  }

  /// Send the callee's answer to the engine.
  Future<Uint8List> anchorAnswer({
    required String callId,
    required String fromTag,
    required String toTag,
    required Uint8List sdp,
    OfferAnswerFlags? flags,
  }) async {
    final res = await _client.answer(
      AnswerRequest(
        callId: callId,
        fromTag: fromTag,
        toTag: toTag,
        sdp: utf8.decode(sdp),
        flags: flags ?? _defaultFlags,
      ),
    );
    return Uint8List.fromList(utf8.encode(res.sdp));
  }

  /// Idempotent teardown. Safe to call on a callId the engine
  /// already forgot — engine returns `{deleted:[]}`.
  Future<DeleteResult> tearDown(String callId, {String? tag}) =>
      _client.deleteCall(callId, tag: tag);

  /// Build a [BodyRewriter] that anchors SDP bodies and passes other
  /// content types through unchanged. The rewriter is stateless;
  /// state lives in rtpengine_dart keyed by callId + tag.
  BodyRewriter asBodyRewriter({
    required String Function(String callId, BodyPhase phase) fromTagFor,
    String Function(String callId, BodyPhase phase)? toTagFor,
  }) {
    return (body, contentType, callId, phase) async {
      if (!_isSdp(contentType)) return body;
      switch (phase) {
        case BodyPhase.aOfferToB:
        case BodyPhase.aReinviteToB:
          return anchorOffer(
            callId: callId,
            fromTag: fromTagFor(callId, phase),
            sdp: body,
          );
        case BodyPhase.bAnswerToA:
        case BodyPhase.bReinviteToA:
          final toTag = toTagFor?.call(callId, phase);
          if (toTag == null) {
            // No callee tag yet — treat as offer.
            return anchorOffer(
              callId: callId,
              fromTag: fromTagFor(callId, phase),
              sdp: body,
            );
          }
          return anchorAnswer(
            callId: callId,
            fromTag: fromTagFor(callId, phase),
            toTag: toTag,
            sdp: body,
          );
      }
    };
  }

  static bool _isSdp(String contentType) {
    final ct = contentType.toLowerCase();
    return ct == 'application/sdp' || ct.startsWith('application/sdp;');
  }
}
