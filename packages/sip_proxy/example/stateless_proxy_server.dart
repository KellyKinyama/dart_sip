// Minimal stateless SIP proxy. Forwards every request to the next-hop
// indicated by its Request-URI. Run with:
//
//   dart run example/stateless_proxy_server.dart [bind-port]
//
// Bind a softphone (or sipp) to this proxy and have it INVITE
// `sip:bob@<real-uas-host>:<port>` — the proxy will resolve and forward.

import 'dart:io';

import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_transport/sip_transport.dart';

Future<void> main(List<String> args) async {
  final port = args.isEmpty ? 5060 : int.parse(args.first);

  final transport = UdpSipTransport(
    bindAddress: InternetAddress.anyIPv4,
    bindPort: port,
  );
  await transport.start();
  stderr.writeln('stateless proxy on ${transport.localEndpoint}');

  transport.events.listen((e) => stderr.writeln('[event] $e'));

  final runner = SipProxyRunner(
    transport: transport,
    router: StatelessProxy(localEndpoint: transport.localEndpoint),
    onDrop: (drop, msg) =>
        stderr.writeln('[drop] ${drop.reason} (from ${msg.source})'),
    onRouterError: (e, st) => stderr.writeln('[error] $e'),
  );
  await runner.start();

  await ProcessSignal.sigint.watch().first;
  await runner.stop();
  await transport.close();
}
