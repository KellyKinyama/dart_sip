// Minimal SIP registrar with on-disk binding persistence, optional
// HTTP Digest authentication, and an optional TLS edge transport.
// Always listens on UDP; when [TLS_PORT], [TLS_CERT_FILE] and
// [TLS_KEY_FILE] are set, also binds a TLS edge on TLS_PORT sharing
// the same Registrar (and therefore the same binding store).
//
//   dart run example/registrar_server.dart [bind-port] [domain] [path]
//
// Environment:
//   USERS_FILE     path to a Digest user list (enables auth)
//   TLS_PORT       TLS listen port (enables TLS edge)
//   TLS_CERT_FILE  PEM cert chain for the TLS edge
//   TLS_KEY_FILE   PEM private key for the TLS edge
//   TLS_KEY_PASS   optional passphrase for TLS_KEY_FILE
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
  final env = Platform.environment;
  final usersFile = env['USERS_FILE'];
  final tlsPortStr = env['TLS_PORT'];
  final tlsCert = env['TLS_CERT_FILE'];
  final tlsKey = env['TLS_KEY_FILE'];
  final tlsKeyPass = env['TLS_KEY_PASS'];

  final udp = UdpSipTransport(
    bindAddress: InternetAddress.anyIPv4,
    bindPort: port,
  );
  await udp.start();
  stderr.writeln('registrar (udp) on ${udp.localEndpoint} for "$domain"');
  udp.events.listen((e) => stderr.writeln('[udp event] $e'));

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

  final runners = <RegistrarRunner>[
    RegistrarRunner(
      transport: udp,
      registrar: registrar,
      onError: (e, _) => stderr.writeln('[udp error] $e'),
    ),
  ];

  TlsSipTransport? tls;
  if (tlsPortStr != null && tlsCert != null && tlsKey != null) {
    final ctx = SecurityContext()
      ..useCertificateChain(tlsCert)
      ..usePrivateKey(tlsKey, password: tlsKeyPass);
    tls = TlsSipTransport(
      bindAddress: InternetAddress.anyIPv4,
      bindPort: int.parse(tlsPortStr),
      serverContext: ctx,
    );
    await tls.start();
    stderr.writeln('registrar (tls) on ${tls.localEndpoint}');
    tls.events.listen((e) => stderr.writeln('[tls event] $e'));
    runners.add(
      RegistrarRunner(
        transport: tls,
        registrar: registrar,
        onError: (e, _) => stderr.writeln('[tls error] $e'),
      ),
    );
  } else if (tlsPortStr != null || tlsCert != null || tlsKey != null) {
    stderr.writeln(
      '[tls] skipped: set TLS_PORT, TLS_CERT_FILE and TLS_KEY_FILE together',
    );
  }

  for (final r in runners) {
    await r.start();
  }

  await ProcessSignal.sigint.watch().first;
  for (final r in runners) {
    await r.stop();
  }
  await udp.close();
  await tls?.close();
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
