// Minimal SIP registrar with on-disk binding persistence. Listens for
// REGISTER on the given UDP port and persists Contact bindings to a
// JSON file (default: bindings.json in the current directory) via
// `JsonFileLocationService`, so registrations survive a restart.
//
//   dart run example/registrar_server.dart [bind-port] [domain] [path]
//
// Point a softphone at the host:port and register an account at
// `sip:<user>@<domain>` (default domain: sip.local).

import 'dart:io';

import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transport/sip_transport.dart';

Future<void> main(List<String> args) async {
  final port = args.isEmpty ? 5060 : int.parse(args.first);
  final domain = args.length >= 2 ? args[1] : 'sip.local';
  final storePath = args.length >= 3 ? args[2] : 'bindings.json';

  final transport = UdpSipTransport(
    bindAddress: InternetAddress.anyIPv4,
    bindPort: port,
  );
  await transport.start();
  stderr.writeln('registrar on ${transport.localEndpoint} for "$domain"');
  transport.events.listen((e) => stderr.writeln('[event] $e'));

  final storeFile = File(storePath);
  final location = await JsonFileLocationService.open(storeFile);
  stderr.writeln(
    '[store] $storePath (${location.totalBindings} loaded binding(s))',
  );

  final registrar = Registrar(
    locationService: location,
    servedDomains: {domain},
  );
  final runner = RegistrarRunner(
    transport: transport,
    registrar: registrar,
    onError: (e, _) => stderr.writeln('[error] $e'),
  );
  await runner.start();

  await ProcessSignal.sigint.watch().first;
  await runner.stop();
  await transport.close();
}
