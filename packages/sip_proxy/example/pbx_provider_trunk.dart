// SIP peering trunk between an Alcatel PBX and a SIP provider.
//
//   PBX (10.1.8.222) <--UDP--> dart_sip proxy <--UDP--> Provider (10.13.96.10)
//
// The proxy is a stateful RFC 3261 §16 forwarder built on top of
// `sip_transaction`, so it absorbs peer retransmissions, drives its
// own retransmits toward the far side, and synthesises 408 / 503 on
// timeout / transport failure. Record-Route is enabled so in-dialog
// requests (BYE, re-INVITE, ...) traverse the same path.
//
// Routing is source-address based: anything received from the PBX is
// forwarded to the provider, and vice versa. Everything else is
// rejected with 403 Forbidden.
//
// Run:
//
//   dart run packages/sip_proxy/example/pbx_provider_trunk.dart \
//     [--bind 0.0.0.0:5060] \
//     [--advertise 10.13.96.1:5060] \
//     [--pbx 10.1.8.222:5060] \
//     [--provider 10.13.96.10:5060]
//
// `--advertise` is the host:port stamped into outbound Via headers.
// It should be the IP the peers can reach this proxy on. Defaults to
// the bind address (fine when the bind address is a real interface
// address, but NOT fine when binding to 0.0.0.0).

import 'dart:async';
import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';

/// Zone-scoped current inbound source. Populated for the duration of
/// every `proxy.handleInbound` call so the request-URI resolver can
/// tell which peer a message came from without touching internal
/// state on `StatefulProxy`.
final Object _srcZoneKey = Object();

Endpoint? _currentSource() => Zone.current[_srcZoneKey] as Endpoint?;

Future<void> main(List<String> argv) async {
  final args = _parseArgs(argv);

  final bindAddr = InternetAddress(args.bindHost);
  final transport = UdpSipTransport(
    bindAddress: bindAddr,
    bindPort: args.bindPort,
  );
  await transport.start();

  // Via / Record-Route advertise address. Falls back to the bind
  // endpoint when --advertise isn't given.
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
    ..writeln('[trunk] bind:      ${transport.localEndpoint}')
    ..writeln('[trunk] advertise: $advertised')
    ..writeln('[trunk] pbx:       $pbx')
    ..writeln('[trunk] provider:  $provider');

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
    recordRoute: true, // keep in-dialog traffic on the same path
    stampNat: true, // received= + rport= per RFC 3581
    onDrop: (reason, msg) =>
        stderr.writeln('[drop] $reason  (from ${msg.source})'),
    resolveRequestUri: (SipUri _) async {
      final src = _currentSource();
      if (src == null) return null;
      final addr = src.address.address;
      if (addr == pbx.address.address) return provider;
      if (addr == provider.address.address) return pbx;
      // Unknown source — refuse to forward.
      return null;
    },
  );

  // We wrap `handleInbound` in a Zone so the resolver can see the
  // per-message source across async gaps. Do NOT reuse the shipped
  // `StatefulProxyRunner` directly here — it doesn't set up the zone.
  final sub = transport.incoming.listen((inbound) {
    // Cheap ACL: any request from an unknown source is dropped at
    // the door so we don't touch the transaction manager for it.
    final srcAddr = inbound.source.address.address;
    if (srcAddr != pbx.address.address && srcAddr != provider.address.address) {
      stderr.writeln('[acl] refusing traffic from ${inbound.source}');
      return;
    }
    runZoned(
      () {
        // Fire-and-forget: handleInbound handles its own errors via
        // onDrop / the transaction manager.
        proxy.handleInbound(inbound).catchError((Object e, StackTrace st) {
          stderr.writeln('[proxy-error] $e\n$st');
        });
      },
      zoneValues: {_srcZoneKey: inbound.source},
    );
  });

  stderr.writeln('[trunk] ready. Ctrl-C to stop.');
  await ProcessSignal.sigint.watch().first;
  stderr.writeln('[trunk] shutting down');
  await sub.cancel();
  await txMgr.shutdown();
  await transport.close();
}

// ---------------------------------------------------------------------------
// CLI arg parsing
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
  // Guard IPv6 literal like [::1]:5060 (rare in this context) —
  // we only accept a plain "host:port" or "host".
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
  dart run packages/sip_proxy/example/pbx_provider_trunk.dart [options]

Options:
  --bind HOST:PORT       Local bind address       (default 0.0.0.0:5060)
  --advertise HOST:PORT  Via / Record-Route addr  (default = --bind)
  --pbx HOST:PORT        PBX peer                 (default 10.1.8.222:5060)
  --provider HOST:PORT   Provider peer            (default 10.13.96.10:5060)
  -h, --help             Show this message
''';
