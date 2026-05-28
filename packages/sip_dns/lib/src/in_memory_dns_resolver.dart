import 'dart:io';

import 'dns_records.dart';
import 'dns_resolver.dart';

/// Test-friendly resolver backed by in-memory maps.
final class InMemoryDnsResolver implements DnsResolver {
  InMemoryDnsResolver({
    Map<String, List<NaptrRecord>>? naptr,
    Map<String, List<SrvRecord>>? srv,
    Map<String, List<InternetAddress>>? addresses,
  })  : _naptr = naptr ?? <String, List<NaptrRecord>>{},
        _srv = srv ?? <String, List<SrvRecord>>{},
        _addresses = addresses ?? <String, List<InternetAddress>>{};

  final Map<String, List<NaptrRecord>> _naptr;
  final Map<String, List<SrvRecord>> _srv;
  final Map<String, List<InternetAddress>> _addresses;

  void putNaptr(String domain, List<NaptrRecord> records) {
    _naptr[domain.toLowerCase()] = records;
  }

  void putSrv(String name, List<SrvRecord> records) {
    _srv[name.toLowerCase()] = records;
  }

  void putAddress(String host, List<InternetAddress> addrs) {
    _addresses[host.toLowerCase()] = addrs;
  }

  @override
  Future<List<NaptrRecord>> resolveNaptr(String domain) async =>
      _naptr[domain.toLowerCase()] ?? const <NaptrRecord>[];

  @override
  Future<List<SrvRecord>> resolveSrv(String name) async =>
      _srv[name.toLowerCase()] ?? const <SrvRecord>[];

  @override
  Future<List<InternetAddress>> resolveAddress(String host) async =>
      _addresses[host.toLowerCase()] ?? const <InternetAddress>[];
}
