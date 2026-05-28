import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';

/// Reply emitted by a UAS handler. Either a status response that the
/// runner should serialize and send, or [UasReply.none] which signals
/// "absorb silently" (used for ACK on a 2xx INVITE, or any case where
/// the application has already produced its own bytes).
@immutable
sealed class UasReply {
  const UasReply();

  /// Generic status reply.
  factory UasReply.status(
    int code,
    String reason, {
    List<int> body,
    String? contentType,
    NameAddr? contact,
    List<MapEntry<String, String>> extraHeaders,
  }) = UasStatusReply;

  /// 100 Trying — no To-tag stamped (RFC 3261 §8.2.6.2).
  factory UasReply.trying() = _Trying;

  /// 180 Ringing.
  factory UasReply.ringing({
    NameAddr? contact,
    List<MapEntry<String, String>> extraHeaders,
  }) = _Ringing;

  /// 200 OK.
  factory UasReply.ok({
    List<int> body,
    String? contentType,
    NameAddr? contact,
    List<MapEntry<String, String>> extraHeaders,
  }) = _Ok;

  /// 486 Busy Here.
  factory UasReply.busy() = _Busy;

  /// No response — runner emits nothing on the wire.
  const factory UasReply.none() = UasNoReply;
}

/// Concrete carrier for a status reply. The runner stamps the
/// dialog-appropriate To-tag and Via headers when serializing.
@immutable
final class UasStatusReply extends UasReply {
  UasStatusReply(
    this.code,
    this.reason, {
    List<int> body = const [],
    this.contentType,
    this.contact,
    List<MapEntry<String, String>> extraHeaders = const [],
  })  : body = List<int>.unmodifiable(body),
        extraHeaders = List<MapEntry<String, String>>.unmodifiable(
          extraHeaders,
        );

  final int code;
  final String reason;
  final List<int> body;
  final String? contentType;
  final NameAddr? contact;
  final List<MapEntry<String, String>> extraHeaders;

  bool get isProvisional => code >= 100 && code < 200;
  bool get isSuccess => code >= 200 && code < 300;
  bool get isFinal => code >= 200;
}

/// Sentinel "no response" reply.
@immutable
final class UasNoReply extends UasReply {
  const UasNoReply();
}

final class _Trying extends UasStatusReply {
  _Trying() : super(100, 'Trying');
}

final class _Ringing extends UasStatusReply {
  _Ringing({
    super.contact,
    super.extraHeaders = const [],
  }) : super(180, 'Ringing');
}

final class _Ok extends UasStatusReply {
  _Ok({
    super.body = const [],
    super.contentType,
    super.contact,
    super.extraHeaders = const [],
  }) : super(200, 'OK');
}

final class _Busy extends UasStatusReply {
  _Busy() : super(486, 'Busy Here');
}
