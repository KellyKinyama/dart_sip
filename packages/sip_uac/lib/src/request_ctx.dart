import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'outbound_request.dart';

const String _magicCookie = 'z9hG4bK';

/// Materialised UAC request: wire bytes, the parsed [SipRequest], plus
/// the metadata downstream layers care about (top-Via branch for
/// transaction matching, Call-ID for dialog correlation, etc.).
@immutable
final class UacRequestCtx {
  const UacRequestCtx({
    required this.method,
    required this.branch,
    required this.destination,
    required this.from,
    required this.to,
    required this.callId,
    required this.cseq,
    required this.contact,
    required this.via,
    required this.bytes,
    required this.parsed,
  });

  final String method;

  /// Top-Via branch (RFC 3261 §17.1.3 transaction identifier).
  final String branch;

  /// Where the bytes go.
  final Endpoint destination;

  /// From address with the runner-stamped tag.
  final NameAddr from;

  /// To address (no tag — initial out-of-dialog request).
  final NameAddr to;

  final String callId;
  final int cseq;
  final NameAddr? contact;
  final ViaHeader via;

  /// Final on-the-wire bytes.
  final Uint8List bytes;

  /// Re-parsed [SipRequest] for downstream layers that need typed
  /// access (e.g. the dialog layer building a UAC-side dialog from a
  /// response).
  final SipRequest parsed;
}

/// Build the wire bytes for an out-of-dialog UAC request and return
/// a [UacRequestCtx]. The caller supplies sensible defaults via the
/// closures (branch / tag / Call-ID generators) and the local Via
/// sent-by [Endpoint].
UacRequestCtx buildUacRequestBytes({
  required OutboundRequest request,
  required Endpoint destination,
  required Endpoint viaSentBy,
  required String Function() branchFactory,
  required String Function() tagFactory,
  required String Function() callIdFactory,
}) {
  final method = request.method.toUpperCase();
  final branch = '$_magicCookie${branchFactory()}';
  final via = ViaHeader(
    protocolName: 'SIP',
    protocolVersion: '2.0',
    transport: viaSentBy.protocol.token,
    host: viaSentBy.address.address,
    port: viaSentBy.port,
    params: SipParams.fromEntries(<MapEntry<String, String?>>[
      MapEntry('branch', branch),
      const MapEntry('rport', null),
    ]),
  );

  final from = _ensureTag(request.from, tagFactory);
  final callId = request.callId ?? callIdFactory();

  final sb = StringBuffer()
    ..write(method)
    ..write(' ')
    ..write(request.requestUri.toString())
    ..write(' SIP/2.0\r\n')
    ..write('Via: ')
    ..write(via.toString())
    ..write('\r\n');
  if (request.maxForwards != null) {
    sb
      ..write('Max-Forwards: ')
      ..write(request.maxForwards)
      ..write('\r\n');
  }
  sb
    ..write('From: ')
    ..write(from.toString())
    ..write('\r\n')
    ..write('To: ')
    ..write(request.to.toString())
    ..write('\r\n')
    ..write('Call-ID: ')
    ..write(callId)
    ..write('\r\n')
    ..write('CSeq: ')
    ..write(request.cseq)
    ..write(' ')
    ..write(method)
    ..write('\r\n');
  if (request.contact != null) {
    sb
      ..write('Contact: ')
      ..write(request.contact!.toString())
      ..write('\r\n');
  }
  if (request.contentType != null) {
    sb
      ..write('Content-Type: ')
      ..write(request.contentType)
      ..write('\r\n');
  }
  for (final h in request.extraHeaders) {
    sb
      ..write(h.key)
      ..write(': ')
      ..write(h.value)
      ..write('\r\n');
  }
  sb
    ..write('Content-Length: ')
    ..write(request.body.length)
    ..write('\r\n\r\n');

  final headerBytes = utf8.encode(sb.toString());
  final Uint8List bytes;
  if (request.body.isEmpty) {
    bytes = Uint8List.fromList(headerBytes);
  } else {
    bytes = Uint8List(headerBytes.length + request.body.length)
      ..setRange(0, headerBytes.length, headerBytes)
      ..setRange(
        headerBytes.length,
        headerBytes.length + request.body.length,
        request.body,
      );
  }

  final parsed = const SipParser().parse(bytes) as SipRequest;
  return UacRequestCtx(
    method: method,
    branch: branch,
    destination: destination,
    from: from,
    to: request.to,
    callId: callId,
    cseq: request.cseq,
    contact: request.contact,
    via: via,
    bytes: bytes,
    parsed: parsed,
  );
}

/// Wire bytes for an in-transaction ACK to a non-2xx INVITE final
/// (RFC 3261 §17.1.1.3). Reuses the INVITE's top-Via branch and CSeq
/// number; the To header is taken verbatim from the response (so the
/// server tag is preserved).
Uint8List buildNon2xxAckBytes({
  required UacRequestCtx invite,
  required SipResponse response,
}) {
  final to = response.firstHeader('to')?.value() ?? invite.to.toString();
  final sb = StringBuffer()
    ..write('ACK ')
    ..write(invite.parsed.requestUri)
    ..write(' SIP/2.0\r\n')
    ..write('Via: ')
    ..write(invite.via.toString())
    ..write('\r\n')
    ..write('Max-Forwards: 70\r\n')
    ..write('From: ')
    ..write(invite.from.toString())
    ..write('\r\n')
    ..write('To: ')
    ..write(to)
    ..write('\r\n')
    ..write('Call-ID: ')
    ..write(invite.callId)
    ..write('\r\n')
    ..write('CSeq: ')
    ..write(invite.cseq)
    ..write(' ACK\r\n')
    ..write('Content-Length: 0\r\n\r\n');
  return Uint8List.fromList(utf8.encode(sb.toString()));
}

/// Wire bytes for a CANCEL of an in-progress INVITE (RFC 3261 §9.1).
/// Reuses the INVITE's top-Via branch and CSeq number; the To-tag (if
/// any) is stripped.
Uint8List buildCancelBytes({required UacRequestCtx invite}) {
  final to = NameAddr(
    displayName: invite.to.displayName,
    uri: invite.to.uri,
    hasAngleBrackets: invite.to.hasAngleBrackets,
    params: SipParams.fromEntries(
      invite.to.params.entries.where((e) => e.key != 'tag').toList(),
    ),
  );
  final sb = StringBuffer()
    ..write('CANCEL ')
    ..write(invite.parsed.requestUri)
    ..write(' SIP/2.0\r\n')
    ..write('Via: ')
    ..write(invite.via.toString())
    ..write('\r\n')
    ..write('Max-Forwards: 70\r\n')
    ..write('From: ')
    ..write(invite.from.toString())
    ..write('\r\n')
    ..write('To: ')
    ..write(to.toString())
    ..write('\r\n')
    ..write('Call-ID: ')
    ..write(invite.callId)
    ..write('\r\n')
    ..write('CSeq: ')
    ..write(invite.cseq)
    ..write(' CANCEL\r\n')
    ..write('Content-Length: 0\r\n\r\n');
  return Uint8List.fromList(utf8.encode(sb.toString()));
}

NameAddr _ensureTag(NameAddr addr, String Function() tagFactory) {
  if (addr.tag != null && addr.tag!.isNotEmpty) return addr;
  final entries = <MapEntry<String, String?>>[
    ...addr.params.entries.where((e) => e.key != 'tag'),
    MapEntry('tag', tagFactory()),
  ];
  return NameAddr(
    displayName: addr.displayName,
    uri: addr.uri,
    hasAngleBrackets: true,
    params: SipParams.fromEntries(entries),
  );
}
