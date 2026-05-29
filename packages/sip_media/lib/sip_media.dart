/// REST client for the rtpengine_dart media bridge.
///
/// WebRTC-first: this package assumes the SIP/WebRTC interworking is
/// being done by rtpengine_dart (ICE-lite + DTLS-SRTP). It does not
/// know anything about legacy SDES or AES-CM-128 negotiation.
///
/// Wire two pieces together:
///   * [RtpengineClient] — typed REST surface (offer/answer/delete +
///     per-leg controls + recording + DTMF + stats).
///   * [FakeRtpengine] — in-process implementation suitable for unit
///     and integration tests of the surrounding SIP stack.
library;

export 'src/client.dart'
    show HttpRtpengineTransport, RtpengineClient, RtpengineTransport;
export 'src/events.dart'
    show
        FakeSseByteSource,
        RtpengineEvent,
        RtpengineEventKind,
        SseByteSource,
        SseEventStream,
        SseProtocolError,
        encodeSseEvent;
export 'src/fake_rtpengine.dart'
    show FakeRtpengine, FakeRtpengineTransport, errorResponse, jsonResponse;
export 'src/http_sse_transport.dart' show HttpSseTransport;
export 'src/media_anchor.dart' show BodyPhase, BodyRewriter, MediaAnchor;
export 'src/models.dart'
    show
        AnswerRequest,
        CallDetail,
        DeleteResult,
        DtmfRequest,
        LegStats,
        OfferAnswerFlags,
        OfferAnswerResponse,
        OfferRequest,
        RtpengineException,
        RtpengineRequest,
        RtpengineResponse;
