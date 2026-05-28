import 'dart:io';

import 'dns_records.dart';

/// Pluggable DNS resolver used by [SipResolver].
///
/// `sip_dns` ships two implementations:
///   * [InMemoryDnsResolver] — for unit tests; you wire up fixtures.
///   * [SystemDnsResolver] — uses `dart:io InternetAddress.lookup`
///     for A/AAAA only; NAPTR/SRV degrade to empty (the §4
///     selection algorithm falls back to A with the default port for
///     the selected transport).
///
/// Real-world deployments will want a SRV+NAPTR-capable resolver
/// (e.g. via `package:dns` or a `dart:io RawDatagramSocket` UDP DNS
/// client). The interface keeps that pluggable.
abstract interface class DnsResolver {
  Future<List<NaptrRecord>> resolveNaptr(String domain);
  Future<List<SrvRecord>> resolveSrv(String name);

  /// Resolve a hostname to one or more addresses.
  Future<List<InternetAddress>> resolveAddress(String host);
}
