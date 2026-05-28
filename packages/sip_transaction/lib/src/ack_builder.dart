import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';

/// Build the ACK for a non-2xx final response to an INVITE
/// (RFC 3261 §17.1.1.3). The ACK reuses the original Request-URI,
/// From, Call-ID, and CSeq number, but uses the response's To header
/// (which carries the To tag chosen by the UAS), and a single Via with
/// the same branch as the original INVITE.
///
/// 2xx ACKs are NOT a transaction-layer concern (RFC 3261 §17.1.1.3
/// last paragraph); the TU constructs and sends them directly.
Uint8List buildNon2xxAck(SipRequest invite, SipResponse response) {
  if (invite.method != 'INVITE') {
    throw ArgumentError.value(invite.method, 'invite.method', 'must be INVITE');
  }
  if (response.statusCode < 300 || response.statusCode > 699) {
    throw ArgumentError.value(
      response.statusCode,
      'response.statusCode',
      'must be 300-699',
    );
  }
  final via = invite.firstHeader('via');
  final from = invite.firstHeader('from');
  final to = response.firstHeader('to');
  final callId = invite.firstHeader('call-id');
  final cseqHeader = invite.firstHeader('cseq');
  if (via == null ||
      from == null ||
      to == null ||
      callId == null ||
      cseqHeader == null) {
    throw ArgumentError(
      'INVITE missing one of Via/From/Call-ID/CSeq, or '
      'response missing To',
    );
  }
  final cseqValue = cseqHeader.value().trim();
  // CSeq is "<number> <method>"; take the leading number.
  final firstSpace = cseqValue.indexOf(RegExp(r'\s'));
  final seqNum = firstSpace < 0
      ? cseqValue
      : cseqValue.substring(0, firstSpace);

  final buf = StringBuffer()
    ..write('ACK ')
    ..write(invite.requestUri)
    ..write(' ')
    ..write(invite.sipVersion)
    ..write('\r\n')
    ..write('Via: ')
    ..write(via.value())
    ..write('\r\n')
    ..write('Max-Forwards: 70\r\n')
    ..write('From: ')
    ..write(from.value())
    ..write('\r\n')
    ..write('To: ')
    ..write(to.value())
    ..write('\r\n')
    ..write('Call-ID: ')
    ..write(callId.value())
    ..write('\r\n')
    ..write('CSeq: ')
    ..write(seqNum)
    ..write(' ACK\r\n')
    ..write('Content-Length: 0\r\n')
    ..write('\r\n');
  return Uint8List.fromList(utf8.encode(buf.toString()));
}
