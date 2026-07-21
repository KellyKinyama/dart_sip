// Runnable B2BUA that sits **behind** the multi-provider trunk proxy
// (`dart_sip/packages/sip_proxy/example/pbx_multi_provider_anchor_trunk.dart`).
//
// Topology:
//
//     PBX / callers                                     backend UAS
//         |                                             (e.g. Asterisk,
//         |  SIP/UDP                                     app server, IVR)
//         v                                                 ^
//   +-----------+    A-leg    +--------------+    B-leg     |
//   |  trunk    |  --UDP-->   |   B2BUA      |  --UDP-->----+
//   |  proxy    |             |  (this file) |
//   +-----------+             +--------------+
//         |
//         | HTTP  /anchor/{offer,answer}  (already done by the trunk)
//         v
//     media_proxy  (rtpengine_dart daemon — anchors RTP)
//
// The trunk stripes headers and anchors media. This B2BUA:
//   * Terminates the A-leg INVITE (own tags / own Call-ID on B-leg).
//   * Picks a backend UAS by the Request-URI user (dial-plan table).
//   * Re-issues a fresh INVITE on the B-leg with a rewritten
//     Request-URI, From (own identity) and To (backend target).
//   * Bridges responses / re-INVITEs / UPDATE / BYE / CANCEL both
//     ways via `B2bua` (see packages/sip_b2bua/lib/src/b2bua.dart).
//   * Leaves the SDP body **untouched** by default — media anchoring
//     is done end-to-end by the trunk. Wire a `bodyRewriter` if you
//     need per-B2BUA media policy on top.
//
// Why a B2BUA behind the trunk?
//   * Different credentials / identity toward the backend than what
//     the caller presents.
//   * Ability to drop the B-leg unilaterally (call transfer, IVR
//     retarget) without the trunk / caller knowing.
//   * Per-leg feature policy that a proxy can't do (session refresh
//     drift, keep-alive, etc.).
//
// Run:
//   # Terminal 1: media_proxy daemon.
//   dart run rtpengine_dart:media_proxy ...
//
//   # Terminal 2: multi-provider trunk (points at this B2BUA as its
//   # `--pbx`; the trunk sees the B2BUA's A-leg as the PBX-side peer).
//   dart run packages/sip_proxy/example/pbx_multi_provider_anchor_trunk.dart \
//     --pbx 127.0.0.1:5070
//
//   # Terminal 3: this B2BUA (defaults: A-leg 127.0.0.1:5070,
//   # B-leg 127.0.0.1:5080, one demo backend on 127.0.0.1:5090).
//   dart run packages/sip_b2bua/example/proxied_b2bua.dart
//
//   # Terminal 4: a real backend UAS (Asterisk, sipp, etc.) on
//   # 127.0.0.1:5090.
//
// See `--help` for the flag list and JSON dial-plan schema.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

// ---------------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------------

class _Backend {
  _Backend({
    required this.name,
    required this.endpoint,
    required this.prefixes,
    this.user,
    this.host,
  });

  final String name;
  final Endpoint endpoint;

  /// E.164-style prefixes this backend serves. `"*"` = catch-all
  /// fallback (only used when no explicit prefix matched).
  final List<String> prefixes;

  /// Optional user-part override for the B-leg Request-URI / To.
  /// When null the caller's user-part (normalised) is passed through.
  final String? user;

  /// Optional host override for the B-leg Request-URI / To. When
  /// null the backend's endpoint host:port is used.
  final String? host;

  @override
  String toString() =>
      '$name(${endpoint.address.address}:${endpoint.port}, '
      'prefixes=${prefixes.join(",")}'
      '${user != null ? ", user=$user" : ""}'
      '${host != null ? ", host=$host" : ""})';
}

class _Config {
  _Config({
    required this.aBind,
    required this.bBind,
    required this.aContactHostPort,
    required this.bContactHostPort,
    required this.identity,
    required this.backends,
  });

  final Endpoint aBind;
  final Endpoint bBind;

  /// host:port the B2BUA advertises in its A-leg / B-leg Contact.
  final String aContactHostPort;
  final String bContactHostPort;

  /// From identity the B2BUA presents to the backend (own AoR).
  final NameAddr identity;

  final List<_Backend> backends;
}

// ---------------------------------------------------------------------------
// Dial-plan
// ---------------------------------------------------------------------------

final class _DialPlan {
  _DialPlan(this._backends);
  final List<_Backend> _backends;

  _Backend? resolve(String rawUser) {
    final user = _normaliseE164(rawUser);
    _Backend? best;
    var bestLen = -1;
    _Backend? fallback;
    for (final b in _backends) {
      for (final prefix in b.prefixes) {
        if (prefix == '*') {
          fallback ??= b;
          continue;
        }
        if (user.startsWith(prefix) && prefix.length > bestLen) {
          bestLen = prefix.length;
          best = b;
        }
      }
    }
    return best ?? fallback;
  }

  static String _normaliseE164(String user) {
    if (user.startsWith('+')) return user;
    if (user.startsWith('00')) return '+${user.substring(2)}';
    return user;
  }
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

Future<void> main(List<String> argv) async {
  final _Config config;
  try {
    config = await _loadConfig(argv);
  } on _CliError catch (e) {
    stderr.writeln(e.message);
    stderr.writeln(_help);
    exit(64);
  }

  final aTransport = UdpSipTransport(
    bindAddress: config.aBind.address,
    bindPort: config.aBind.port,
  );
  final bTransport = UdpSipTransport(
    bindAddress: config.bBind.address,
    bindPort: config.bBind.port,
  );
  await aTransport.start();
  await bTransport.start();

  final aContact = NameAddr.parse('<sip:b2bua@${config.aContactHostPort}>');
  final bContact = NameAddr.parse('<sip:b2bua@${config.bContactHostPort}>');

  final dialPlan = _DialPlan(config.backends);

  stderr
    ..writeln('[b2bua] a-leg bind:    ${aTransport.localEndpoint}')
    ..writeln('[b2bua] b-leg bind:    ${bTransport.localEndpoint}')
    ..writeln('[b2bua] a-leg contact: ${aContact.uri}')
    ..writeln('[b2bua] b-leg contact: ${bContact.uri}')
    ..writeln('[b2bua] b-leg from:    ${config.identity.uri}')
    ..writeln('[b2bua] backends:');
  for (final b in config.backends) {
    stderr.writeln('           - $b');
  }

  aTransport.events.listen((e) => stderr.writeln('[a-transport] $e'));
  bTransport.events.listen((e) => stderr.writeln('[b-transport] $e'));

  final b2bua = B2bua(
    aTransport: aTransport,
    bTransport: bTransport,
    aLocalContact: aContact,
    bLocalContact: bContact,
    b2buaFrom: config.identity,
    onError: (e, st) => stderr.writeln('[b2bua-error] $e\n$st'),
    routeInvite: (inbound) async {
      final req = inbound.message as SipRequest;
      final SipUri ru;
      try {
        ru = SipUri.parse(req.requestUri);
      } on SipParseError catch (e) {
        stderr.writeln('[route] bad Request-URI "${req.requestUri}": $e');
        return null;
      }
      final rawUser = ru.user ?? '';
      final backend = dialPlan.resolve(rawUser);
      if (backend == null) {
        stderr.writeln(
          '[route] no backend for user="$rawUser" from ${inbound.source}',
        );
        return null;
      }

      final targetUser = backend.user ?? rawUser;
      final targetHost =
          backend.host ??
          '${backend.endpoint.address.address}:${backend.endpoint.port}';
      final bRequestUri = SipUri.parse('sip:$targetUser@$targetHost');
      final bTo = NameAddr.parse('<sip:$targetUser@$targetHost>');

      stderr.writeln(
        '[route] "$rawUser" -> backend=${backend.name} '
        'ru=$bRequestUri dest=${backend.endpoint.address.address}'
        ':${backend.endpoint.port}',
      );

      return B2buaRoute(
        destination: backend.endpoint,
        requestUri: bRequestUri,
        to: bTo,
        from: config.identity,
      );
    },
  );

  await b2bua.start();

  stderr.writeln('[b2bua] ready. Ctrl-C to stop.');
  final sigint = ProcessSignal.sigint.watch().listen((_) {});
  await sigint.asFuture<void>();
  stderr.writeln('[b2bua] shutting down');
  await b2bua.stop();
  await aTransport.close();
  await bTransport.close();
}

// ---------------------------------------------------------------------------
// Config loading
// ---------------------------------------------------------------------------

class _CliError implements Exception {
  _CliError(this.message);
  final String message;
}

Future<_Config> _loadConfig(List<String> argv) async {
  String? configPath;
  String? aBindArg;
  String? bBindArg;
  String? aContactArg;
  String? bContactArg;
  String? identityArg;

  for (var i = 0; i < argv.length; i++) {
    final a = argv[i];
    String take() {
      if (i + 1 >= argv.length) throw _CliError('missing value for $a');
      return argv[++i];
    }

    switch (a) {
      case '--config':
        configPath = take();
      case '--a-bind':
        aBindArg = take();
      case '--b-bind':
        bBindArg = take();
      case '--a-contact':
        aContactArg = take();
      case '--b-contact':
        bContactArg = take();
      case '--identity':
        identityArg = take();
      case '-h' || '--help':
        stdout.writeln(_help);
        exit(0);
      default:
        throw _CliError('unknown arg: $a');
    }
  }

  final base = configPath != null
      ? await _readJsonConfig(configPath)
      : _demoDefaults();

  final aBind = _parseEndpoint(aBindArg ?? base.aBindRaw, defaultPort: 5070);
  final bBind = _parseEndpoint(bBindArg ?? base.bBindRaw, defaultPort: 5080);
  final aContactHostPort =
      aContactArg ??
      base.aContactHostPort ??
      '${aBind.address.address}:${aBind.port}';
  final bContactHostPort =
      bContactArg ??
      base.bContactHostPort ??
      '${bBind.address.address}:${bBind.port}';
  final identity = NameAddr.parse(identityArg ?? base.identityRaw);

  if (base.backends.isEmpty) {
    throw _CliError('at least one backend must be configured');
  }

  return _Config(
    aBind: aBind,
    bBind: bBind,
    aContactHostPort: aContactHostPort,
    bContactHostPort: bContactHostPort,
    identity: identity,
    backends: base.backends,
  );
}

class _Draft {
  _Draft({
    required this.aBindRaw,
    required this.bBindRaw,
    required this.aContactHostPort,
    required this.bContactHostPort,
    required this.identityRaw,
    required this.backends,
  });

  final String aBindRaw;
  final String bBindRaw;
  final String? aContactHostPort;
  final String? bContactHostPort;
  final String identityRaw;
  final List<_Backend> backends;
}

Future<_Draft> _readJsonConfig(String path) async {
  final file = File(path);
  if (!await file.exists()) {
    throw _CliError('config file not found: $path');
  }
  final Object? root;
  try {
    root = jsonDecode(await file.readAsString());
  } on FormatException catch (e) {
    throw _CliError('invalid JSON in $path: ${e.message}');
  }
  if (root is! Map) {
    throw _CliError('config root must be a JSON object');
  }

  final aBindRaw = (root['aBind'] as String?) ?? '0.0.0.0:5070';
  final bBindRaw = (root['bBind'] as String?) ?? '0.0.0.0:5080';
  final aContact = root['aContact'] as String?;
  final bContact = root['bContact'] as String?;
  final identityRaw = (root['identity'] as String?) ?? '<sip:b2bua@localhost>';

  final backendsJson = root['backends'];
  if (backendsJson is! List || backendsJson.isEmpty) {
    throw _CliError('config: "backends" must be a non-empty array');
  }
  final backends = <_Backend>[];
  for (final entry in backendsJson) {
    if (entry is! Map) {
      throw _CliError('config: each backend must be an object');
    }
    final name = entry['name'] as String?;
    final endpoint = entry['endpoint'] as String?;
    final prefixesRaw = entry['prefixes'];
    if (name == null || endpoint == null || prefixesRaw is! List) {
      throw _CliError('config: backend entry needs name, endpoint, prefixes[]');
    }
    final prefixes = <String>[
      for (final p in prefixesRaw)
        if (p is String && p.isNotEmpty) p,
    ];
    if (prefixes.isEmpty) {
      throw _CliError('config: backend "$name" has no non-empty prefixes');
    }
    backends.add(
      _Backend(
        name: name,
        endpoint: _parseEndpoint(endpoint, defaultPort: 5060),
        prefixes: prefixes,
        user: entry['user'] as String?,
        host: entry['host'] as String?,
      ),
    );
  }

  return _Draft(
    aBindRaw: aBindRaw,
    bBindRaw: bBindRaw,
    aContactHostPort: aContact,
    bContactHostPort: bContact,
    identityRaw: identityRaw,
    backends: backends,
  );
}

/// Loopback-friendly demo dial-plan. Overridable at any time with
/// `--config`. All backends dial 127.0.0.1:5090 so a single test UAS
/// (sipp / Asterisk / another Dart process) can absorb every route.
_Draft _demoDefaults() {
  return _Draft(
    aBindRaw: '127.0.0.1:5070',
    bBindRaw: '127.0.0.1:5080',
    aContactHostPort: null,
    bContactHostPort: null,
    identityRaw: '<sip:b2bua@example.test>',
    backends: [
      _Backend(
        name: 'ivr',
        endpoint: _parseEndpoint('127.0.0.1:5090', defaultPort: 5060),
        prefixes: const ['+2601'],
        user: 'ivr',
      ),
      _Backend(
        name: 'sales',
        endpoint: _parseEndpoint('127.0.0.1:5090', defaultPort: 5060),
        prefixes: const ['+2602'],
        user: 'sales',
      ),
      _Backend(
        name: 'support',
        endpoint: _parseEndpoint('127.0.0.1:5090', defaultPort: 5060),
        prefixes: const ['+2603'],
        user: 'support',
      ),
      _Backend(
        name: 'default',
        endpoint: _parseEndpoint('127.0.0.1:5090', defaultPort: 5060),
        prefixes: const ['*'],
      ),
    ],
  );
}

Endpoint _parseEndpoint(String s, {required int defaultPort}) {
  final i = s.lastIndexOf(':');
  final host = i < 0 ? s : s.substring(0, i);
  final port = i < 0
      ? defaultPort
      : (int.tryParse(s.substring(i + 1)) ??
            (throw _CliError('bad port in "$s"')));
  return Endpoint(
    address: InternetAddress(host),
    port: port,
    protocol: TransportProtocol.udp,
  );
}

const _help = '''
Usage:
  dart run packages/sip_b2bua/example/proxied_b2bua.dart [options]

A back-to-back user agent that sits behind the multi-provider trunk
proxy. The trunk points at this B2BUA's A-leg as its --pbx target;
this B2BUA re-originates each call on its B-leg toward a backend
picked from a prefix dial-plan.

Options:
  --config FILE          JSON configuration file (schema below). If
                         omitted a loopback demo dial-plan is used.
  --a-bind HOST:PORT     A-leg listen address (default 127.0.0.1:5070).
                         The trunk should point --pbx at this.
  --b-bind HOST:PORT     B-leg listen address (default 127.0.0.1:5080).
                         Backend UAS should reply here.
  --a-contact HOST:PORT  host:port advertised in the A-leg Contact
                         (default = --a-bind).
  --b-contact HOST:PORT  host:port advertised in the B-leg Contact
                         (default = --b-bind).
  --identity URI         From identity on outgoing B-leg INVITEs
                         (default "<sip:b2bua@example.test>").
  -h, --help             Show this message.

Config JSON schema:

  {
    "aBind":     "0.0.0.0:5070",
    "bBind":     "0.0.0.0:5080",
    "aContact":  "10.13.96.2:5070",
    "bContact":  "10.13.96.2:5080",
    "identity":  "<sip:b2bua@example.test>",
    "backends": [
      { "name": "ivr",     "endpoint": "10.13.96.90:5060", "prefixes": ["+2601"], "user": "ivr"     },
      { "name": "sales",   "endpoint": "10.13.96.90:5060", "prefixes": ["+2602"], "user": "sales"   },
      { "name": "support", "endpoint": "10.13.96.90:5060", "prefixes": ["+2603"], "user": "support" },
      { "name": "default", "endpoint": "10.13.96.90:5060", "prefixes": ["*"] }
    ]
  }

Backend routing:
  * Longest-prefix match against the E.164-normalised Request-URI
    user; leading "00" is normalised to "+" before matching. "*" is
    a catch-all fallback used only when nothing else matched.
  * `user` (optional) overrides the user-part on the B-leg
    Request-URI / To. Use this when the backend is IVR/queue-based
    and the E.164 dialled number is just a route hint.
  * `host` (optional) overrides the host:port on the B-leg
    Request-URI / To. Handy when the backend expects a specific SIP
    domain but the actual transport target is different.

Bridged methods (via B2bua):
  INVITE  -> initial call setup, mirrors provisional + final status.
  CANCEL  -> mirrored on the B-leg while the INVITE is unanswered.
  ACK     -> generated automatically on the B-leg 2xx.
  BYE     -> mirrored either direction.
  re-INVITE / UPDATE / REFER / NOTIFY -> mirrored either direction,
    body + Content-Type forwarded verbatim.

Note: media anchoring is done by the trunk (media_proxy), not by
this B2BUA. If you need per-B2BUA SDP rewriting, wire the
`bodyRewriter` argument of `B2bua`.
''';
