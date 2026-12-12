import 'dart:io';
import 'dart:math';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'dns_records.dart';
import 'dns_resolver.dart';

/// Resolves a SIP URI to an ordered list of [Endpoint]s per RFC 3263
/// §4. Failover is the caller's job: try the head first, fall through
/// on a transport-layer failure.
///
/// Scope:
///   * Transport selection from the URI scheme and `transport`
///     parameter (UDP / TCP / TLS / WS / WSS).
///   * Numeric IP literal and explicit-port shortcuts (§4.2).
///   * NAPTR (§4.1): SIP+D2U / SIP+D2T / SIPS+D2T / SIP+D2W /
///     SIPS+D2W; lowest order, lowest preference wins.
///   * SRV (§4.2 + RFC 2782): sorted by ascending priority; within
///     a priority group, targets are picked by weighted random.
///   * A/AAAA fallback with the default port for the chosen transport.
///
/// Out of scope for this phase: the `maddr` URI parameter override,
/// SIPS-only NAPTR filtering rules around fallback to non-SIPS, and
/// DNSSEC validation. Easy to layer later.
final class SipResolver {
  SipResolver({
    required this.resolver,
    Random? random,
    Set<TransportProtocol>? supportedTransports,
  })  : _random = random ?? Random(),
        _supported = supportedTransports ?? const <TransportProtocol>{
          TransportProtocol.udp,
          TransportProtocol.tcp,
          TransportProtocol.tls,
          TransportProtocol.ws,
          TransportProtocol.wss,
        };

  final DnsResolver resolver;
  final Random _random;
  final Set<TransportProtocol> _supported;

  /// Resolve [uri] into an ordered list of [Endpoint]s.
  Future<List<Endpoint>> resolve(SipUri uri) async {
    if (uri.scheme != 'sip' && uri.scheme != 'sips') {
      throw ArgumentError.value(uri, 'uri', 'sip_dns only resolves sip/sips');
    }

    final transport = _selectTransport(uri);
    final ip = _tryParseIp(uri.host);

    // §4.2 — numeric IP literal: skip NAPTR/SRV entirely.
    if (ip != null) {
      return <Endpoint>[
        Endpoint(
          address: ip,
          port: uri.port ?? transport.defaultPort,
          protocol: transport,
        ),
      ];
    }

    // §4.2 — explicit port present: skip NAPTR/SRV, go straight to A.
    if (uri.port != null) {
      final addrs = await resolver.resolveAddress(uri.host);
      return [
        for (final a in addrs)
          Endpoint(address: a, port: uri.port!, protocol: transport),
      ];
    }

    // §4.1 — transport explicit (URI param or sips → TLS): jump to SRV
    // for that one transport.
    final transportExplicit = uri.transport != null || uri.scheme == 'sips';
    if (transportExplicit) {
      final srv = await resolver.resolveSrv(_srvName(transport, uri.host));
      if (srv.isNotEmpty) {
        return _expandSrv(srv, transport);
      }
      // §4.2 fallback — A with default port for the chosen transport.
      final addrs = await resolver.resolveAddress(uri.host);
      return [
        for (final a in addrs)
          Endpoint(
            address: a,
            port: transport.defaultPort,
            protocol: transport,
          ),
      ];
    }

    // §4.1 — try NAPTR.
    final naptr = await resolver.resolveNaptr(uri.host);
    final naptrForSip = _filterNaptr(naptr);
    if (naptrForSip.isNotEmpty) {
      final out = <Endpoint>[];
      for (final n in naptrForSip) {
        final txp = _transportForService(n.services);
        if (txp == null) continue;
        final srv = await resolver.resolveSrv(n.replacement);
        out.addAll(await _expandSrv(srv, txp));
      }
      if (out.isNotEmpty) return out;
    }

    // §4.1 — no NAPTR: probe SRV for every supported transport in a
    // fixed preference order (UDP first per legacy convention).
    final probeOrder = <TransportProtocol>[
      TransportProtocol.udp,
      TransportProtocol.tcp,
      TransportProtocol.tls,
      TransportProtocol.ws,
      TransportProtocol.wss,
      TransportProtocol.quic,
    ].where(_supported.contains).toList();

    for (final t in probeOrder) {
      final srv = await resolver.resolveSrv(_srvName(t, uri.host));
      if (srv.isNotEmpty) {
        return _expandSrv(srv, t);
      }
    }

    // §4.2 — last resort: A with UDP default port.
    final addrs = await resolver.resolveAddress(uri.host);
    return [
      for (final a in addrs)
        Endpoint(
          address: a,
          port: TransportProtocol.udp.defaultPort,
          protocol: TransportProtocol.udp,
        ),
    ];
  }

  TransportProtocol _selectTransport(SipUri uri) {
    final t = uri.transport;
    if (t != null) {
      switch (t) {
        case 'udp':
          return TransportProtocol.udp;
        case 'tcp':
          return TransportProtocol.tcp;
        case 'tls':
          return TransportProtocol.tls;
        case 'ws':
          return TransportProtocol.ws;
        case 'wss':
          return TransportProtocol.wss;
        case 'quic':
          return TransportProtocol.quic;
      }
    }
    return uri.scheme == 'sips'
        ? TransportProtocol.tls
        : TransportProtocol.udp;
  }

  String _srvName(TransportProtocol t, String host) {
    switch (t) {
      case TransportProtocol.udp:
        return '_sip._udp.$host';
      case TransportProtocol.tcp:
        return '_sip._tcp.$host';
      case TransportProtocol.tls:
        return '_sips._tcp.$host';
      case TransportProtocol.ws:
        return '_sip._ws.$host';
      case TransportProtocol.wss:
        return '_sips._wss.$host';
      // Not registered with IANA: SIP over QUIC has no RFC yet.
      case TransportProtocol.quic:
        return '_sips._quic.$host';
    }
  }

  Iterable<NaptrRecord> _filterNaptr(List<NaptrRecord> rs) {
    final eligible = rs
        .where((r) => r.flags.toUpperCase() == 'S')
        .where((r) => _transportForService(r.services) != null)
        .toList()
      ..sort((a, b) {
        final c = a.order.compareTo(b.order);
        return c != 0 ? c : a.preference.compareTo(b.preference);
      });
    return eligible;
  }

  TransportProtocol? _transportForService(String svc) {
    switch (svc.toUpperCase()) {
      case 'SIP+D2U':
        return _supported.contains(TransportProtocol.udp)
            ? TransportProtocol.udp
            : null;
      case 'SIP+D2T':
        return _supported.contains(TransportProtocol.tcp)
            ? TransportProtocol.tcp
            : null;
      case 'SIPS+D2T':
        return _supported.contains(TransportProtocol.tls)
            ? TransportProtocol.tls
            : null;
      case 'SIP+D2W':
        return _supported.contains(TransportProtocol.ws)
            ? TransportProtocol.ws
            : null;
      case 'SIPS+D2W':
        return _supported.contains(TransportProtocol.wss)
            ? TransportProtocol.wss
            : null;
      // Not registered with IANA (no RFC yet), like `_sips._quic`.
      case 'SIPS+D2Q':
        return _supported.contains(TransportProtocol.quic)
            ? TransportProtocol.quic
            : null;
      default:
        return null;
    }
  }

  /// Expand SRV records into a list of endpoints, applying RFC 2782
  /// weighted random selection within each priority group and
  /// resolving each SRV target to one or more addresses.
  Future<List<Endpoint>> _expandSrv(
    List<SrvRecord> srv,
    TransportProtocol transport,
  ) async {
    if (srv.isEmpty) return const <Endpoint>[];
    final byPriority = <int, List<SrvRecord>>{};
    for (final r in srv) {
      // RFC 2782: port 0 means "service decidedly not available".
      if (r.port == 0) continue;
      (byPriority[r.priority] ??= <SrvRecord>[]).add(r);
    }
    final priorities = byPriority.keys.toList()..sort();
    final out = <Endpoint>[];
    for (final p in priorities) {
      final group = _orderByWeight(byPriority[p]!);
      for (final r in group) {
        // SRV targets are RFC 1035 hostnames; resolve to A/AAAA.
        final ip = _tryParseIp(r.target);
        if (ip != null) {
          out.add(
            Endpoint(address: ip, port: r.port, protocol: transport),
          );
          continue;
        }
        final addrs = await resolver.resolveAddress(r.target);
        for (final a in addrs) {
          out.add(
            Endpoint(address: a, port: r.port, protocol: transport),
          );
        }
      }
    }
    return out;
  }

  /// RFC 2782 — Selecting an SRV record.
  ///
  /// Weighted random selection within the same priority group, with
  /// running sums. Returns the records in the order they were drawn.
  List<SrvRecord> _orderByWeight(List<SrvRecord> group) {
    // Special-case: weight 0 records must come first per RFC 2782.
    final zeros = group.where((r) => r.weight == 0).toList();
    final rest = group.where((r) => r.weight != 0).toList();
    final ordered = <SrvRecord>[...zeros];
    while (rest.isNotEmpty) {
      var total = 0;
      final running = <int>[];
      for (final r in rest) {
        total += r.weight;
        running.add(total);
      }
      final pick = _random.nextInt(total) + 1;
      var i = 0;
      while (i < running.length && running[i] < pick) {
        i++;
      }
      ordered.add(rest.removeAt(i.clamp(0, rest.length - 1)));
    }
    return ordered;
  }

  static InternetAddress? _tryParseIp(String host) {
    final h = host.startsWith('[') && host.endsWith(']')
        ? host.substring(1, host.length - 1)
        : host;
    return InternetAddress.tryParse(h);
  }
}
