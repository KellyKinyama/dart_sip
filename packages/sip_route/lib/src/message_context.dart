import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

/// Lazily-parsed view of a SIP request used by the routing layer.
///
/// Wraps a [SipRequest] plus optional transport metadata (source /
/// local endpoints) and memoises the typed-header parses that
/// pseudo-variables and predicates need (From, To, Request-URI,
/// CSeq, Via). Each accessor is computed on first read and cached.
///
/// Routing is request-oriented; responses are not modelled in
/// leg 1 of P22.
final class MessageContext {
  MessageContext({required this.request, this.source, this.local});

  /// Build a context from an inbound wire message. Throws
  /// [ArgumentError] if [inbound] carries a response — the routing
  /// engine operates on requests only.
  factory MessageContext.fromInbound(InboundSipMessage inbound) {
    final m = inbound.message;
    if (m is! SipRequest) {
      throw ArgumentError(
        'MessageContext expects a SipRequest; got ${m.runtimeType}',
      );
    }
    return MessageContext(
      request: m,
      source: inbound.source,
      local: inbound.local,
    );
  }

  final SipRequest request;

  /// Where the request was received from. `null` when the context is
  /// constructed without transport metadata (e.g. in unit tests).
  final Endpoint? source;

  /// Which local listener accepted the request.
  final Endpoint? local;

  SipUri? _requestUri;
  SipUri get requestUri => _requestUri ??= SipUri.parse(request.requestUri);

  NameAddr? _from;
  NameAddr get from => _from ??= request.parseFrom();

  NameAddr? _to;
  NameAddr get to => _to ??= request.parseTo();

  CSeqHeader? _cseq;
  CSeqHeader get cseq => _cseq ??= request.parseCSeq();

  List<ViaHeader>? _vias;
  List<ViaHeader> get vias => _vias ??= request.parseVias();
}
