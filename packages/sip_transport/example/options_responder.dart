// A minimal stateless OPTIONS responder. Run with:
//   dart run example/options_responder.dart [port]
//
// Then probe it with sipsak / sipp / another SIP UA on the chosen port.

import 'dart:convert';
import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

Future<void> main(List<String> args) async {
  final port = args.isEmpty ? 5060 : int.parse(args.first);

  final transport = UdpSipTransport(
    bindAddress: InternetAddress.anyIPv4,
    bindPort: port,
  );
  await transport.start();
  stderr.writeln('OPTIONS responder listening on ${transport.localEndpoint}');

  transport.events.listen((e) => stderr.writeln('[event] $e'));

  transport.incoming.listen((inbound) async {
    final msg = inbound.message;
    if (msg is! SipRequest) return;
    stderr.writeln(
      '<- ${msg.method} from ${inbound.source} (${inbound.sizeBytes}B)',
    );
    if (msg.method == SipMethod.options) {
      await _reply(transport, inbound, 200, 'OK');
    } else {
      await _reply(transport, inbound, 405, 'Method Not Allowed');
    }
  });

  // Run forever.
  await ProcessSignal.sigint.watch().first;
  await transport.close();
}

Future<void> _reply(
  UdpSipTransport transport,
  InboundSipMessage inbound,
  int code,
  String reason,
) async {
  final req = inbound.message as SipRequest;
  final via = req.firstHeader('via')!.value();
  final from = req.firstHeader('from')!.value();
  final to = req.firstHeader('to')!.value();
  final callId = req.callId!;
  final cseq = req.firstHeader('cseq')!.value();

  final wire =
      'SIP/2.0 $code $reason\r\n'
      'Via: $via\r\n'
      'From: $from\r\n'
      'To: $to\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: $cseq\r\n'
      'Content-Length: 0\r\n'
      '\r\n';
  await transport.send(utf8.encode(wire), inbound.source);
}
