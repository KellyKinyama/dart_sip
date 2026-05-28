import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

/// Build a canonical INVITE wire string for tests.
String buildInviteWire({
  String requestUri = 'sip:bob@server.example.com',
  String fromTag = 'a',
  String? toTag,
  String callId = 'call-1',
  int cseq = 1,
  String branch = 'z9hG4bKtest1',
  String fromHost = '10.0.0.1',
  int fromPort = 5060,
}) {
  final toExtra = toTag != null ? ';tag=$toTag' : '';
  return 'INVITE $requestUri SIP/2.0\r\n'
      'Via: SIP/2.0/UDP $fromHost:$fromPort;branch=$branch\r\n'
      'Max-Forwards: 70\r\n'
      'To: <$requestUri>$toExtra\r\n'
      'From: <sip:alice@$fromHost>;tag=$fromTag\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: $cseq INVITE\r\n'
      'Content-Length: 0\r\n'
      '\r\n';
}

/// Build a canonical OPTIONS wire (a non-INVITE).
String buildOptionsWire({
  String requestUri = 'sip:server.example.com',
  String branch = 'z9hG4bKopt1',
  String fromHost = '10.0.0.1',
  int fromPort = 5060,
  int cseq = 2,
  String callId = 'call-opts',
}) =>
    'OPTIONS $requestUri SIP/2.0\r\n'
    'Via: SIP/2.0/UDP $fromHost:$fromPort;branch=$branch\r\n'
    'Max-Forwards: 70\r\n'
    'To: <$requestUri>\r\n'
    'From: <sip:alice@$fromHost>;tag=optx\r\n'
    'Call-ID: $callId\r\n'
    'CSeq: $cseq OPTIONS\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

/// Build a canonical response wire matching a parsed [request]. Pass
/// [toTag] to add a To tag (needed for non-100 responses).
String buildResponseWire(
  SipRequest request, {
  required int status,
  required String reason,
  String? toTag,
}) {
  final viaLines = StringBuffer();
  for (final h in request.headersOf('via')) {
    viaLines.write('Via: ${h.value()}\r\n');
  }
  final toValue = request.firstHeader('to')!.value();
  final toFinal = toTag != null && !toValue.contains(';tag=')
      ? '$toValue;tag=$toTag'
      : toValue;
  return 'SIP/2.0 $status $reason\r\n'
      '$viaLines'
      'From: ${request.firstHeader('from')!.value()}\r\n'
      'To: $toFinal\r\n'
      'Call-ID: ${request.firstHeader('call-id')!.value()}\r\n'
      'CSeq: ${request.firstHeader('cseq')!.value()}\r\n'
      'Content-Length: 0\r\n'
      '\r\n';
}

Uint8List wire(String s) => Uint8List.fromList(utf8.encode(s));

Endpoint udpEndpoint(String host, int port) => Endpoint(
  address: InternetAddress(host),
  port: port,
  protocol: TransportProtocol.udp,
);

/// Default test remote.
Endpoint get testRemote => udpEndpoint('127.0.0.1', 5060);

/// Default test local (used as sent-by for outgoing client tx keys).
Endpoint get testLocal => udpEndpoint('127.0.0.1', 5070);
