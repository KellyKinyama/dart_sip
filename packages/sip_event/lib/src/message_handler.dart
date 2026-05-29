import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';

/// A parsed inbound SIP MESSAGE request, surfaced to the
/// application-level delivery callback.
@immutable
final class IncomingMessage {
  const IncomingMessage({
    required this.fromAor,
    required this.toAor,
    required this.callId,
    required this.contentType,
    required this.body,
    required this.request,
  });

  final String fromAor;
  final String toAor;
  final String callId;
  final String contentType;
  final Uint8List body;
  final SipRequest request;
}

/// Outcome of an attempted application-level delivery. Maps to the
/// final SIP response status returned to the sender.
enum MessageDelivery {
  /// 200 OK — the message has been delivered to the user.
  delivered,

  /// 202 Accepted — the message is queued for later delivery.
  queued,

  /// 480 Temporarily Unavailable — recipient is known but offline.
  unavailable,

  /// 486 Busy Here — recipient is online but rejecting messages.
  busy,

  /// 403 Forbidden — sender is not permitted to message this AOR.
  forbidden,

  /// 404 Not Found — recipient AOR is unknown.
  notFound,
}

typedef MessageDeliverer = FutureOr<MessageDelivery> Function(IncomingMessage);

/// Outcome of a single inbound MESSAGE pass.
@immutable
final class MessageOutcome {
  const MessageOutcome({
    required this.statusCode,
    required this.reason,
    required this.wire,
    this.message,
    this.delivery,
  });

  final int statusCode;
  final String reason;
  final Uint8List wire;

  /// Parsed message body & metadata, populated when the request
  /// reached the delivery stage (success or upstream rejection).
  /// `null` for protocol-layer rejections (405/415/413/400).
  final IncomingMessage? message;

  /// Result returned by the delivery callback. `null` when the
  /// handler short-circuited or no deliverer is wired.
  final MessageDelivery? delivery;
}

/// RFC 3428 SIP MESSAGE handler — stateless from a dialog
/// perspective, validates content type and body length, then
/// delegates final acceptance to an application deliverer.
final class MessageHandler {
  MessageHandler({
    this.acceptedContentTypes = const {
      'text/plain',
      'text/html',
      'message/cpim',
    },
    this.maxBodyBytes = 1300,
    MessageDeliverer? deliverer,
    DigestChallenger? authenticator,
    String authHeaderName = 'authorization',
  }) : _deliver = deliverer,
       _auth = authenticator,
       _authHeader = authHeaderName;

  /// Media types accepted in an inbound MESSAGE body. Matched
  /// case-insensitively against the `Content-Type` value with
  /// parameters stripped.
  final Set<String> acceptedContentTypes;

  /// RFC 3428 §8 recommends keeping non-congestion-controlled
  /// MESSAGE bodies under ~1300 bytes. Requests larger than this
  /// are rejected with 413.
  final int maxBodyBytes;

  final MessageDeliverer? _deliver;
  final DigestChallenger? _auth;
  final String _authHeader;

  Future<MessageOutcome> handle(SipRequest req) async {
    if (req.method != 'MESSAGE') {
      return _reject(
        req,
        405,
        'Method Not Allowed',
        extra: const [('Allow', 'MESSAGE')],
      );
    }

    if (_auth != null) {
      final v = await _auth.verifyRequest(req, headerName: _authHeader);
      if (v.result != AuthResult.ok) {
        final challenge = _auth.buildChallenge(
          stale: v.result == AuthResult.stale,
        );
        final isProxy = _authHeader == 'proxy-authorization';
        return _reject(
          req,
          isProxy ? 407 : 401,
          isProxy ? 'Proxy Authentication Required' : 'Unauthorized',
          extra: [
            (
              isProxy ? 'Proxy-Authenticate' : 'WWW-Authenticate',
              challenge.toString(),
            ),
          ],
        );
      }
    }

    final body = req.bodyBytes();

    if (body.isNotEmpty) {
      if (body.length > maxBodyBytes) {
        return _reject(req, 413, 'Request Entity Too Large');
      }
      final ctHeader = req.firstHeader('content-type');
      if (ctHeader == null) {
        return _reject(req, 400, 'Missing Content-Type');
      }
      final ct = _bareContentType(ctHeader.value());
      if (!acceptedContentTypes.any((a) => a.toLowerCase() == ct)) {
        return _reject(
          req,
          415,
          'Unsupported Media Type',
          extra: [('Accept', acceptedContentTypes.join(', '))],
        );
      }
    }

    final toAddr = _addrOrNull(req.firstHeader('to')?.value());
    final fromAddr = _addrOrNull(req.firstHeader('from')?.value());
    final callIdH = req.firstHeader('call-id');
    if (toAddr == null || fromAddr == null || callIdH == null) {
      return _reject(req, 400, 'Malformed addressing headers');
    }

    final msg = IncomingMessage(
      fromAor: _aorOf(fromAddr),
      toAor: _aorOf(toAddr),
      callId: callIdH.value(),
      contentType:
          req.firstHeader('content-type')?.value() ??
          'application/octet-stream',
      body: body,
      request: req,
    );

    final delivery = _deliver == null
        ? MessageDelivery.queued
        : await _deliver(msg);

    final (code, reason) = switch (delivery) {
      MessageDelivery.delivered => (200, 'OK'),
      MessageDelivery.queued => (202, 'Accepted'),
      MessageDelivery.unavailable => (480, 'Temporarily Unavailable'),
      MessageDelivery.busy => (486, 'Busy Here'),
      MessageDelivery.forbidden => (403, 'Forbidden'),
      MessageDelivery.notFound => (404, 'Not Found'),
    };

    return MessageOutcome(
      statusCode: code,
      reason: reason,
      wire: _buildResponse(req, code, reason),
      message: msg,
      delivery: delivery,
    );
  }

  MessageOutcome _reject(
    SipRequest req,
    int code,
    String reason, {
    List<(String, String)> extra = const [],
  }) {
    return MessageOutcome(
      statusCode: code,
      reason: reason,
      wire: _buildResponse(req, code, reason, extra: extra),
    );
  }

  Uint8List _buildResponse(
    SipRequest req,
    int code,
    String reason, {
    List<(String, String)> extra = const [],
  }) {
    final sb = StringBuffer('SIP/2.0 $code $reason\r\n');
    _copyHeader(sb, req, 'via', multi: true);
    _copyHeader(sb, req, 'from');
    _copyHeader(sb, req, 'to');
    _copyHeader(sb, req, 'call-id');
    _copyHeader(sb, req, 'cseq');
    for (final (name, value) in extra) {
      sb
        ..write(name)
        ..write(': ')
        ..write(value)
        ..write('\r\n');
    }
    sb.write('Content-Length: 0\r\n\r\n');
    return Uint8List.fromList(utf8.encode(sb.toString()));
  }

  static void _copyHeader(
    StringBuffer sb,
    SipRequest req,
    String name, {
    bool multi = false,
  }) {
    final wire = switch (name) {
      'via' => 'Via',
      'from' => 'From',
      'to' => 'To',
      'call-id' => 'Call-ID',
      'cseq' => 'CSeq',
      _ => name,
    };
    if (multi) {
      for (final h in req.headersOf(name)) {
        sb
          ..write(wire)
          ..write(': ')
          ..write(h.value())
          ..write('\r\n');
      }
      return;
    }
    final h = req.firstHeader(name);
    if (h != null) {
      sb
        ..write(wire)
        ..write(': ')
        ..write(h.value())
        ..write('\r\n');
    }
  }

  static String _bareContentType(String raw) {
    final semi = raw.indexOf(';');
    final base = (semi < 0 ? raw : raw.substring(0, semi)).trim();
    return base.toLowerCase();
  }

  static NameAddr? _addrOrNull(String? value) {
    if (value == null) return null;
    try {
      return NameAddr.parse(value);
    } on FormatException {
      return null;
    }
  }

  static String _aorOf(NameAddr addr) {
    final u = addr.uri;
    final host = u.host.toLowerCase();
    final user = u.user;
    return user == null || user.isEmpty
        ? '${u.scheme}:$host'
        : '${u.scheme}:$user@$host';
  }
}
