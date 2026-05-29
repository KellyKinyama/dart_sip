import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'routing_action.dart';

/// Build a [ReplyAction] for an inbound [SipRequest] with the given
/// status. Mirrors the request's Via stack, From, To, Call-ID and
/// CSeq, sets Content-Length to 0, and optionally appends
/// [extraHeaders] (one per `MapEntry`, name-as-given).
///
/// Used by [RoutedRouter] and `sip_proxy.GuardedRouter` so locally
/// generated responses share a single wire-shape.
ReplyAction buildLocalReply(
  InboundSipMessage inbound,
  SipRequest req,
  int code,
  String reason, {
  List<MapEntry<String, String>> extraHeaders = const [],
}) {
  final viaValues = <String>[for (final h in req.headersOf('via')) h.value()];
  final from = req.firstHeader('from')?.value() ?? '';
  final to = req.firstHeader('to')?.value() ?? '';
  final callId = req.callId ?? '';
  final cseq = req.firstHeader('cseq')?.value() ?? '';
  final buf = StringBuffer()
    ..write('SIP/2.0 ')
    ..write(code)
    ..write(' ')
    ..write(reason)
    ..write('\r\n');
  for (final v in viaValues) {
    buf
      ..write('Via: ')
      ..write(v)
      ..write('\r\n');
  }
  buf
    ..write('From: ')
    ..write(from)
    ..write('\r\n')
    ..write('To: ')
    ..write(to)
    ..write('\r\n')
    ..write('Call-ID: ')
    ..write(callId)
    ..write('\r\n')
    ..write('CSeq: ')
    ..write(cseq)
    ..write('\r\n');
  for (final h in extraHeaders) {
    buf
      ..write(h.key)
      ..write(': ')
      ..write(h.value)
      ..write('\r\n');
  }
  buf
    ..write('Content-Length: 0\r\n')
    ..write('\r\n');
  final bytes = Uint8List.fromList(utf8.encode(buf.toString()));
  return ReplyAction(
    bytes: bytes,
    destination: inbound.source,
    statusCode: code,
  );
}
