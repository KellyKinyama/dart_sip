// Sanitising SIP trunk between an Alcatel PBX and a SIP provider.
//
// Same source-based routing as `pbx_provider_trunk.dart`, but this
// variant runs a per-direction header + SDP scrubber over every
// inbound request before the stateful proxy forwards it — so we can
// strip things the Alcatel side chokes on.
//
// Motivating example: a Huawei Softx3000 (upstream provider) sent
//
//   INVITE sip:0211446740@10.15.51.58;user=phone SIP/2.0
//   Via: SIP/2.0/UDP 10.13.96.10:5060;branch=z9hG4bKi29zu3h5d0iz54zhozehu2e55
//   Route: <sip:10.15.51.58:5060;transport=udp;lr>
//   ...
//   P-Access-Network-Info: GEN-ACCESS;"area-number=+260"
//   P-Asserted-Identity: <tel:+260955662349>
//   P-Early-Media: supported
//   Supported: 100rel,timer,histinfo,precondition
//   Min-SE: 90
//   Session-Expires: 1800;refresher=uac
//   ...
//   a=curr:qos local sendrecv
//   a=des:qos mandatory local sendrecv
//   a=3gOoBTC
//
// and the PBX rejected it (Route pointing at the PBX itself,
// preconditions in the SDP, unknown 3GPP attributes).
//
// The scrubber:
//   * drops ALL Route headers (both directions) — this proxy uses
//     Record-Route so no upstream Route is needed on the far side;
//   * drops a configurable set of headers per direction (defaults
//     target the P-* / RFC 4028 / RFC 3312 stuff most Alcaltel builds
//     don't like);
//   * rewrites the SDP body to strip RFC 3312 precondition attributes
//     (`a=curr:`, `a=des:`, `a=conf:`) and any `a=` line whose
//     attribute name is in a configurable blocklist (default:
//     `3gOoBTC`).
//
// Everything else — transactions, retransmissions, CANCEL, in-dialog
// routing via Record-Route — behaves exactly like the un-scrubbed
// trunk.
//
// Run:
//
//   dart run packages/sip_proxy/example/pbx_provider_scrub_trunk.dart \
//     [--bind 0.0.0.0:5060] \
//     [--advertise 10.13.96.1:5060] \
//     [--pbx 10.1.8.222:5060] \
//     [--provider 10.13.96.10:5060]

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';

/// Header names (canonical lower-case) that this proxy strips from
/// requests heading TOWARDS the PBX. Route is stripped separately
/// (both directions).
const _stripToPbx = <String>{
  'p-access-network-info',
  'p-asserted-identity',
  'p-preferred-identity',
  'p-early-media',
  'p-charging-vector',
  'p-charging-function-addresses',
  'p-visited-network-id',
  'session-expires',
  'min-se',
  'history-info',
  'reason',
  'privacy',
  'diversion',
};

/// Header names stripped from requests heading TOWARDS the provider.
/// Kept minimal by default — providers are usually more tolerant than
/// legacy PBXes.
const _stripToProvider = <String>{
  // add here if the provider trips on something the PBX emits
};

/// SDP `a=<name>[:<params>]` attribute names to drop entirely, in
/// EITHER direction. RFC 3312 preconditions + Huawei/3GPP vendor
/// attributes that Alcatel doesn't parse.
const _sdpAttrBlocklist = <String>{
  'curr', // RFC 3312
  'des', // RFC 3312
  'conf', // RFC 3312
  '3gOoBTC', // Huawei/3GPP vendor
};

// ---------------------------------------------------------------------------
// Zone-scoped inbound source (same pattern as pbx_provider_trunk.dart).
// ---------------------------------------------------------------------------

final Object _srcZoneKey = Object();

Endpoint? _currentSource() => Zone.current[_srcZoneKey] as Endpoint?;

// ---------------------------------------------------------------------------

Future<void> main(List<String> argv) async {
  final args = _parseArgs(argv);

  final transport = UdpSipTransport(
    bindAddress: InternetAddress(args.bindHost),
    bindPort: args.bindPort,
  );
  await transport.start();

  final advertised = Endpoint(
    address: InternetAddress(args.advertiseHost ?? args.bindHost),
    port: args.advertisePort ?? args.bindPort,
    protocol: TransportProtocol.udp,
  );
  final pbx = Endpoint(
    address: InternetAddress(args.pbxHost),
    port: args.pbxPort,
    protocol: TransportProtocol.udp,
  );
  final provider = Endpoint(
    address: InternetAddress(args.providerHost),
    port: args.providerPort,
    protocol: TransportProtocol.udp,
  );

  stderr
    ..writeln('[scrub-trunk] bind:      ${transport.localEndpoint}')
    ..writeln('[scrub-trunk] advertise: $advertised')
    ..writeln('[scrub-trunk] pbx:       $pbx')
    ..writeln('[scrub-trunk] provider:  $provider')
    ..writeln('[scrub-trunk] strip -> pbx:      ${_stripToPbx.join(", ")}')
    ..writeln(
        '[scrub-trunk] sdp attr blocklist: ${_sdpAttrBlocklist.join(", ")}');

  transport.events.listen((e) => stderr.writeln('[transport] $e'));

  final txMgr = TransactionManager(
    scheduler: const SystemScheduler(),
    send: (bytes, dest) async {
      await transport.send(bytes, dest);
    },
  );

  final proxy = StatefulProxy(
    localEndpoint: advertised,
    transactionManager: txMgr,
    recordRoute: true,
    stampNat: true,
    onDrop: (reason, msg) =>
        stderr.writeln('[drop] $reason  (from ${msg.source})'),
    resolveRequestUri: (SipUri _) async {
      final src = _currentSource();
      if (src == null) return null;
      final addr = src.address.address;
      if (addr == pbx.address.address) return provider;
      if (addr == provider.address.address) return pbx;
      return null;
    },
  );

  const parser = SipParser();

  final sub = transport.incoming.listen((inbound) {
    final srcAddr = inbound.source.address.address;
    final isFromPbx = srcAddr == pbx.address.address;
    final isFromProvider = srcAddr == provider.address.address;
    if (!isFromPbx && !isFromProvider) {
      stderr.writeln('[acl] refusing traffic from ${inbound.source}');
      return;
    }

    // Only requests get scrubbed. Responses flow back through the
    // transaction / Via stack untouched.
    final message = inbound.message;
    InboundSipMessage effective = inbound;
    if (message is SipRequest) {
      final scrubbed = _scrubRequest(
        message,
        toPbx: isFromProvider,
        parser: parser,
      );
      if (scrubbed != null) {
        effective = InboundSipMessage(
          message: scrubbed,
          source: inbound.source,
          local: inbound.local,
          receivedAt: inbound.receivedAt,
        );
      }
    }

    runZoned(
      () {
        proxy.handleInbound(effective).catchError((Object e, StackTrace st) {
          stderr.writeln('[proxy-error] $e\n$st');
        });
      },
      zoneValues: {_srcZoneKey: inbound.source},
    );
  });

  stderr.writeln('[scrub-trunk] ready. Ctrl-C to stop.');
  await ProcessSignal.sigint.watch().first;
  stderr.writeln('[scrub-trunk] shutting down');
  await sub.cancel();
  await txMgr.shutdown();
  await transport.close();
}

// ---------------------------------------------------------------------------
// Scrubber
// ---------------------------------------------------------------------------

/// Returns `null` when nothing changed (fast path: forward original
/// bytes). Otherwise returns a freshly-parsed [SipRequest] with the
/// scrubbed wire representation.
SipRequest? _scrubRequest(
  SipRequest req, {
  required bool toPbx,
  required SipParser parser,
}) {
  final builder = SipWireBuilder.from(req);
  var changed = false;

  // Route: always strip on this trunk. Both peers are direct neighbors;
  // any Route header they hand us is either pointing at themselves
  // (Softx3000's habit) or at some internal core network we can't
  // reach. Record-Route (enabled on the StatefulProxy) still puts US
  // in the response path.
  while (builder.removeFirstHeader('route')) {
    changed = true;
  }

  // Header blocklist per direction.
  final blocklist = toPbx ? _stripToPbx : _stripToProvider;
  for (final name in blocklist) {
    while (builder.removeFirstHeader(name)) {
      changed = true;
    }
  }

  // "Supported:" — strip only the tokens the PBX is known to hate, keep
  // any others.
  if (toPbx) {
    final supported = req.firstHeader('supported');
    if (supported != null) {
      final cleaned = _filterSupported(
        supported.value(),
        drop: const {'100rel', 'timer', 'histinfo', 'precondition'},
      );
      if (cleaned == null) {
        // All tokens filtered — drop the header entirely.
        if (builder.removeFirstHeader('supported')) changed = true;
      } else if (cleaned != supported.value().trim()) {
        builder.replaceFirstHeader('supported', cleaned);
        changed = true;
      }
    }
    // Require: same treatment. Anything left after filtering would
    // force the PBX to answer 420 Bad Extension anyway.
    final require = req.firstHeader('require');
    if (require != null) {
      final cleaned = _filterSupported(
        require.value(),
        drop: const {'100rel', 'timer', 'histinfo', 'precondition'},
      );
      if (cleaned == null) {
        if (builder.removeFirstHeader('require')) changed = true;
      } else if (cleaned != require.value().trim()) {
        builder.replaceFirstHeader('require', cleaned);
        changed = true;
      }
    }
  }

  // SDP scrub.
  final ct = req.firstHeader('content-type')?.value().toLowerCase() ?? '';
  if (ct.startsWith('application/sdp') && req.bodyLength > 0) {
    final original = req.bodyBytes();
    final scrubbed = _scrubSdp(original);
    if (scrubbed != null) {
      builder.setBody(scrubbed);
      changed = true;
    }
  }

  if (!changed) return null;

  final bytes = builder.build();
  try {
    return parser.parse(bytes) as SipRequest;
  } on SipParseError catch (e) {
    stderr.writeln('[scrub] re-parse failed: $e — forwarding original');
    return null;
  }
}

/// Filter a comma-separated `Supported` / `Require` value by dropping
/// any tokens listed in [drop]. Returns `null` when no tokens survive.
String? _filterSupported(String value, {required Set<String> drop}) {
  final tokens = <String>[];
  for (final t in value.split(',')) {
    final trimmed = t.trim();
    if (trimmed.isEmpty) continue;
    if (drop.contains(trimmed.toLowerCase())) continue;
    tokens.add(trimmed);
  }
  if (tokens.isEmpty) return null;
  return tokens.join(', ');
}

/// SDP scrubber: strips `a=` lines whose attribute name is in
/// [_sdpAttrBlocklist]. Returns `null` when nothing needed to change.
///
/// Preserves the original CRLF / LF line-ending style of the source
/// blob so wireshark diffs stay small.
Uint8List? _scrubSdp(Uint8List body) {
  final text = utf8.decode(body, allowMalformed: true);
  final usesCrlf = text.contains('\r\n');
  final eol = usesCrlf ? '\r\n' : '\n';
  final lines = usesCrlf ? text.split('\r\n') : text.split('\n');

  final kept = <String>[];
  var changed = false;
  for (final line in lines) {
    if (line.startsWith('a=')) {
      final rest = line.substring(2);
      final colon = rest.indexOf(':');
      final attrName = colon < 0 ? rest : rest.substring(0, colon);
      if (_sdpAttrBlocklist.contains(attrName)) {
        changed = true;
        continue;
      }
    }
    kept.add(line);
  }
  if (!changed) return null;
  return Uint8List.fromList(utf8.encode(kept.join(eol)));
}

// ---------------------------------------------------------------------------
// CLI arg parsing (identical shape to pbx_provider_trunk.dart)
// ---------------------------------------------------------------------------

class _Args {
  _Args({
    required this.bindHost,
    required this.bindPort,
    required this.advertiseHost,
    required this.advertisePort,
    required this.pbxHost,
    required this.pbxPort,
    required this.providerHost,
    required this.providerPort,
  });

  final String bindHost;
  final int bindPort;
  final String? advertiseHost;
  final int? advertisePort;
  final String pbxHost;
  final int pbxPort;
  final String providerHost;
  final int providerPort;
}

_Args _parseArgs(List<String> argv) {
  var bindHost = '0.0.0.0';
  var bindPort = 5060;
  String? advertiseHost;
  int? advertisePort;
  var pbxHost = '10.1.8.222';
  var pbxPort = 5060;
  var providerHost = '10.13.96.10';
  var providerPort = 5060;

  for (var i = 0; i < argv.length; i++) {
    final a = argv[i];
    String take() {
      if (i + 1 >= argv.length) {
        stderr.writeln('missing value for $a');
        exit(64);
      }
      return argv[++i];
    }

    switch (a) {
      case '--bind':
        final hp = _splitHostPort(take(), 5060);
        bindHost = hp.host;
        bindPort = hp.port;
      case '--advertise':
        final hp = _splitHostPort(take(), 5060);
        advertiseHost = hp.host;
        advertisePort = hp.port;
      case '--pbx':
        final hp = _splitHostPort(take(), 5060);
        pbxHost = hp.host;
        pbxPort = hp.port;
      case '--provider':
        final hp = _splitHostPort(take(), 5060);
        providerHost = hp.host;
        providerPort = hp.port;
      case '-h' || '--help':
        stdout.writeln(_help);
        exit(0);
      default:
        stderr.writeln('unknown arg: $a');
        stderr.writeln(_help);
        exit(64);
    }
  }

  return _Args(
    bindHost: bindHost,
    bindPort: bindPort,
    advertiseHost: advertiseHost,
    advertisePort: advertisePort,
    pbxHost: pbxHost,
    pbxPort: pbxPort,
    providerHost: providerHost,
    providerPort: providerPort,
  );
}

({String host, int port}) _splitHostPort(String s, int defaultPort) {
  final i = s.lastIndexOf(':');
  if (i < 0) return (host: s, port: defaultPort);
  final host = s.substring(0, i);
  final portStr = s.substring(i + 1);
  final port = int.tryParse(portStr);
  if (port == null) {
    stderr.writeln('bad port in "$s"');
    exit(64);
  }
  return (host: host, port: port);
}

const _help = '''
Usage:
  dart run packages/sip_proxy/example/pbx_provider_scrub_trunk.dart [options]

Options:
  --bind HOST:PORT       Local bind address       (default 0.0.0.0:5060)
  --advertise HOST:PORT  Via / Record-Route addr  (default = --bind)
  --pbx HOST:PORT        PBX peer                 (default 10.1.8.222:5060)
  --provider HOST:PORT   Provider peer            (default 10.13.96.10:5060)
  -h, --help             Show this message

Strips (in addition to the un-scrubbed trunk):
  * Route: (all occurrences, both directions)
  * P-Access-Network-Info, P-Asserted-Identity, P-Preferred-Identity,
    P-Early-Media, P-Charging-Vector, P-Charging-Function-Addresses,
    P-Visited-Network-ID, Session-Expires, Min-SE, History-Info,
    Reason, Privacy, Diversion  (only on requests heading to the PBX)
  * "100rel", "timer", "histinfo", "precondition" tokens from
    Supported / Require  (only on requests heading to the PBX)
  * SDP attributes: a=curr, a=des, a=conf, a=3gOoBTC  (both directions)
''';
