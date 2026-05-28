import 'dart:io';

import 'dns_records.dart';
import 'dns_resolver.dart';

/// A-only resolver using `dart:io InternetAddress.lookup`.
///
/// NAPTR / SRV always return empty — the §4 selection algorithm
/// falls back to A with the default port for the selected transport.
/// This is enough for development against IP literals or DNS names
/// that don't publish SRV records.
final class SystemDnsResolver implements DnsResolver {
  const SystemDnsResolver();

  @override
  Future<List<NaptrRecord>> resolveNaptr(String domain) async =>
      const <NaptrRecord>[];

  @override
  Future<List<SrvRecord>> resolveSrv(String name) async =>
      const <SrvRecord>[];

  @override
  Future<List<InternetAddress>> resolveAddress(String host) async {
    try {
      return await InternetAddress.lookup(host);
    } on SocketException {
      return const <InternetAddress>[];
    }
  }
}
