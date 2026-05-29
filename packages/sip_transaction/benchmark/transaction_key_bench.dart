// TransactionKey.forRequest throughput. The proxy hot loop calls
// this on every inbound message to dispatch retransmissions, so
// any regression directly costs cps.

import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transaction/sip_transaction.dart';

import '../../../tool/bench/harness.dart';

const _invite =
    'INVITE sip:bob@biloxi.example.com SIP/2.0\r\n'
    'Via: SIP/2.0/UDP pc33.atlanta.example.com;branch=z9hG4bKnashds8\r\n'
    'Max-Forwards: 70\r\n'
    'To: Bob <sip:bob@biloxi.example.com>\r\n'
    'From: Alice <sip:alice@atlanta.example.com>;tag=1928301774\r\n'
    'Call-ID: a84b4c76e66710\r\n'
    'CSeq: 314159 INVITE\r\n'
    'Content-Length: 0\r\n\r\n';

void main() {
  const parser = SipParser();
  final req = parser.parse(Uint8List.fromList(_invite.codeUnits)) as SipRequest;
  Bench.run('sip_transaction', 'TransactionKey.forRequest INVITE', () {
    TransactionKey.forRequest(req);
  });
}
