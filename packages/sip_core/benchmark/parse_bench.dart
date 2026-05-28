import 'dart:convert';
import 'dart:typed_data';

import 'package:benchmark_harness/benchmark_harness.dart';
import 'package:sip_core/sip_core.dart';

Uint8List _buildInvite() {
  const sdp =
      'v=0\r\n'
      'o=alice 53655765 2353687637 IN IP4 pc33.atlanta.example.com\r\n'
      's=Session SDP\r\n'
      'c=IN IP4 pc33.atlanta.example.com\r\n'
      't=0 0\r\n'
      'm=audio 49170 RTP/AVP 0 8 97\r\n'
      'a=rtpmap:0 PCMU/8000\r\n'
      'a=rtpmap:8 PCMA/8000\r\n'
      'a=rtpmap:97 iLBC/8000\r\n'
      'a=sendrecv\r\n'
      'a=rtcp:49171\r\n'
      'a=ptime:20\r\n';
  final body = utf8.encode(sdp);
  final head = utf8.encode(
    'INVITE sip:bob@biloxi.example.com SIP/2.0\r\n'
    'Via: SIP/2.0/UDP pc33.atlanta.example.com:5060'
    ';branch=z9hG4bK776asdhds;rport\r\n'
    'Max-Forwards: 70\r\n'
    'To: Bob <sip:bob@biloxi.example.com>\r\n'
    'From: "Alice" <sip:alice@atlanta.example.com>;tag=1928301774\r\n'
    'Call-ID: a84b4c76e66710@pc33.atlanta.example.com\r\n'
    'CSeq: 314159 INVITE\r\n'
    'Contact: <sip:alice@pc33.atlanta.example.com>\r\n'
    'Allow: INVITE, ACK, CANCEL, OPTIONS, BYE, REFER, NOTIFY, MESSAGE, '
    'SUBSCRIBE, INFO, UPDATE\r\n'
    'Supported: replaces, 100rel, timer, gruu\r\n'
    'User-Agent: dart_sip-bench/0.0.1\r\n'
    'Content-Type: application/sdp\r\n'
    'Content-Length: ${body.length}\r\n'
    '\r\n',
  );
  final out = Uint8List(head.length + body.length)
    ..setRange(0, head.length, head)
    ..setRange(head.length, head.length + body.length, body);
  return out;
}

final Uint8List _invite = _buildInvite();

final class ParseWireBench extends BenchmarkBase {
  ParseWireBench() : super('SipParser.parse (~1KB INVITE, wire only)');
  static const _p = SipParser();
  @override
  void run() {
    _p.parse(_invite);
  }
}

final class ParseAndTypedBench extends BenchmarkBase {
  ParseAndTypedBench()
    : super('SipParser.parse + Via/From/To/CSeq/Contact (~1KB INVITE)');
  static const _p = SipParser();
  @override
  void run() {
    final msg = _p.parse(_invite);
    msg.parseVias();
    msg.parseFrom();
    msg.parseTo();
    msg.parseCSeq();
    msg.parseContacts();
  }
}

void main() {
  print('Message size: ${_invite.length} bytes\n');
  ParseWireBench().report();
  ParseAndTypedBench().report();
}
