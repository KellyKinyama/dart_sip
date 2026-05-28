// Minimal SIP registrar with on-disk binding persistence and
// optional HTTP Digest authentication. Listens for REGISTER on the
// given UDP port and persists Contact bindings to a JSON file
// (default: bindings.json in the current directory) via
// `JsonFileLocationService`, so registrations survive a restart.
// When [USERS_FILE] is set, REGISTERs are challenged with Digest
// (realm = domain) and verified against a `user:password` file
// (one per line, `#` for comments).
//
//   dart run example/registrar_server.dart [bind-port] [domain] [path]
//
// Environment:
//   USERS_FILE  path to a Digest user list (enables authentication)
//
// Point a softphone at the host:port and register an account at
// `sip:<user>@<domain>` (default domain: sip.local).

import 'dart:io';

import 'package:sip_auth/sip_auth.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transport/sip_transport.dart';

Future<void> main(List<String> args) async {
  final port = args.isEmpty ? 5060 : int.parse(args.first);
  final domain = args.length >= 2 ? args[1] : 'sip.local';
  final storePath = args.length >= 3 ? args[2] : 'bindings.json';
  final usersFile = Platform.environment['USERS_FILE'];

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

  DigestChallenger? authenticator;
  if (usersFile != null) {
    final users = _loadUsers(File(usersFile));
    stderr.writeln(
      '[auth] digest realm="$domain" users=${users.length} ($usersFile)',
    );
    authenticator = DigestChallenger(
      realm: domain,
      passwordLookup: (username, realm) async {
        if (realm != domain) return null;
        final pw = users[username];
        if (pw == null) return null;
        return Credentials.password(pw);
      },
    );
  }

  final registrar = Registrar(
    locationService: location,
    servedDomains: {domain},
    authenticator: authenticator,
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

Map<String, String> _loadUsers(File f) {
  final out = <String, String>{};
  for (final raw in f.readAsLinesSync()) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final colon = line.indexOf(':');
    if (colon <= 0) continue;
    out[line.substring(0, colon).trim()] = line.substring(colon + 1).trim();
  }
  return out;
}
