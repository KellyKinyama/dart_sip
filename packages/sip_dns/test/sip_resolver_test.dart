import 'dart:io';
import 'dart:math';

import 'package:sip_core/sip_core.dart';
import 'package:sip_dns/sip_dns.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

final _v4 = InternetAddress('192.0.2.10');
final _v4b = InternetAddress('192.0.2.11');
final _v6 = InternetAddress('2001:db8::1');

InMemoryDnsResolver _resolver({
  Map<String, List<InternetAddress>>? a,
  Map<String, List<SrvRecord>>? srv,
  Map<String, List<NaptrRecord>>? naptr,
}) =>
    InMemoryDnsResolver(addresses: a, srv: srv, naptr: naptr);

SipResolver _sipResolver(InMemoryDnsResolver r, {Random? rng}) =>
    SipResolver(resolver: r, random: rng ?? Random(0));

void main() {
  group('SipResolver — shortcuts (§4.2)', () {
    test('numeric IPv4 literal: no DNS, uses URI port + default UDP', () async {
      final r = _resolver();
      final out = await _sipResolver(r).resolve(SipUri.parse('sip:192.0.2.5'));
      expect(out, [
        Endpoint(
          address: InternetAddress('192.0.2.5'),
          port: 5060,
          protocol: TransportProtocol.udp,
        ),
      ]);
    });

    test('numeric IPv6 literal in brackets', () async {
      final r = _resolver();
      final out = await _sipResolver(r)
          .resolve(SipUri.parse('sip:[2001:db8::5]:5070;transport=tcp'));
      expect(out, hasLength(1));
      expect(out.single.port, 5070);
      expect(out.single.protocol, TransportProtocol.tcp);
      expect(out.single.address.address, '2001:db8::5');
    });

    test('sips scheme defaults to TLS + port 5061', () async {
      final r = _resolver();
      final out = await _sipResolver(r).resolve(SipUri.parse('sips:10.0.0.1'));
      expect(out.single.protocol, TransportProtocol.tls);
      expect(out.single.port, 5061);
    });

    test('explicit port: skip SRV, do A with given port + default transport',
        () async {
      final r = _resolver(a: {'sip.example.com': [_v4]});
      final out = await _sipResolver(r)
          .resolve(SipUri.parse('sip:sip.example.com:5080'));
      expect(out, [
        Endpoint(address: _v4, port: 5080, protocol: TransportProtocol.udp),
      ]);
    });

    test('transport=tcp param picks TCP', () async {
      final r = _resolver(a: {'sip.example.com': [_v4]});
      final out = await _sipResolver(r)
          .resolve(SipUri.parse('sip:sip.example.com;transport=tcp'));
      // transport explicit + no SRV → A with default port for TCP (5060).
      expect(out, [
        Endpoint(address: _v4, port: 5060, protocol: TransportProtocol.tcp),
      ]);
    });
  });

  group('SipResolver — SRV (§4.2 + RFC 2782)', () {
    test('transport explicit: SRV target resolves to A with SRV port',
        () async {
      final r = _resolver(
        srv: {
          '_sip._tcp.example.com': [
            const SrvRecord(
              priority: 10,
              weight: 0,
              port: 6060,
              target: 'tcp.example.com',
            ),
          ],
        },
        a: {'tcp.example.com': [_v4, _v4b]},
      );
      final out = await _sipResolver(r)
          .resolve(SipUri.parse('sip:example.com;transport=tcp'));
      expect(out, [
        Endpoint(address: _v4, port: 6060, protocol: TransportProtocol.tcp),
        Endpoint(address: _v4b, port: 6060, protocol: TransportProtocol.tcp),
      ]);
    });

    test('priority groups ordered ascending; port 0 records dropped',
        () async {
      final r = _resolver(
        srv: {
          '_sip._udp.example.com': [
            const SrvRecord(priority: 20, weight: 0, port: 5060, target: 'b'),
            const SrvRecord(priority: 10, weight: 0, port: 5060, target: 'a'),
            const SrvRecord(priority: 5, weight: 0, port: 0, target: 'dead'),
          ],
        },
        a: {'a': [_v4], 'b': [_v4b]},
      );
      final out = await _sipResolver(r)
          .resolve(SipUri.parse('sip:example.com;transport=udp'));
      expect(out.map((e) => e.address.address), ['192.0.2.10', '192.0.2.11']);
    });

    test('SRV target that is a numeric IP literal is used directly',
        () async {
      final r = _resolver(
        srv: {
          '_sips._tcp.example.com': [
            const SrvRecord(
              priority: 10,
              weight: 0,
              port: 5070,
              target: '203.0.113.7',
            ),
          ],
        },
      );
      final out =
          await _sipResolver(r).resolve(SipUri.parse('sips:example.com'));
      expect(out, [
        Endpoint(
          address: InternetAddress('203.0.113.7'),
          port: 5070,
          protocol: TransportProtocol.tls,
        ),
      ]);
    });

    test('no SRV and no NAPTR: A with UDP default port (last-resort)',
        () async {
      final r = _resolver(a: {'plain.example': [_v4]});
      final out =
          await _sipResolver(r).resolve(SipUri.parse('sip:plain.example'));
      expect(out, [
        Endpoint(address: _v4, port: 5060, protocol: TransportProtocol.udp),
      ]);
    });

    test('no SRV under transport-explicit: A with that transport default',
        () async {
      final r = _resolver(a: {'tls.example': [_v6]});
      final out = await _sipResolver(r).resolve(SipUri.parse('sips:tls.example'));
      expect(out, [
        Endpoint(address: _v6, port: 5061, protocol: TransportProtocol.tls),
      ]);
    });
  });

  group('SipResolver — NAPTR (§4.1)', () {
    test('NAPTR drives transport choice; TCP entry preferred by order',
        () async {
      final r = _resolver(
        naptr: {
          'example.com': [
            const NaptrRecord(
              order: 50,
              preference: 50,
              flags: 'S',
              services: 'SIP+D2T',
              regexp: '',
              replacement: '_sip._tcp.example.com',
            ),
            const NaptrRecord(
              order: 100,
              preference: 50,
              flags: 'S',
              services: 'SIP+D2U',
              regexp: '',
              replacement: '_sip._udp.example.com',
            ),
          ],
        },
        srv: {
          '_sip._tcp.example.com': [
            const SrvRecord(
              priority: 10,
              weight: 0,
              port: 5060,
              target: 'tcp.example.com',
            ),
          ],
          '_sip._udp.example.com': [
            const SrvRecord(
              priority: 10,
              weight: 0,
              port: 5060,
              target: 'udp.example.com',
            ),
          ],
        },
        a: {
          'tcp.example.com': [_v4],
          'udp.example.com': [_v4b],
        },
      );
      final out =
          await _sipResolver(r).resolve(SipUri.parse('sip:example.com'));
      // TCP (order 50) first, then UDP (order 100).
      expect(out, [
        Endpoint(address: _v4, port: 5060, protocol: TransportProtocol.tcp),
        Endpoint(address: _v4b, port: 5060, protocol: TransportProtocol.udp),
      ]);
    });

    test('NAPTR with unsupported service is filtered out', () async {
      final r = _resolver(
        naptr: {
          'example.com': [
            const NaptrRecord(
              order: 10,
              preference: 0,
              flags: 'S',
              services: 'SIPS+D2T',
              regexp: '',
              replacement: '_sips._tcp.example.com',
            ),
          ],
          // No SRV defined → falls back to per-transport probe; we
          // also drop the SIPS NAPTR entry since TLS isn't supported.
        },
        a: {'example.com': [_v4]},
      );
      // Restrict supported transports to UDP only.
      final res = SipResolver(
        resolver: r,
        supportedTransports: const {TransportProtocol.udp},
        random: Random(0),
      );
      final out = await res.resolve(SipUri.parse('sip:example.com'));
      // NAPTR yields nothing usable → SRV probe (UDP only) misses →
      // A-record fallback with UDP default.
      expect(out, [
        Endpoint(address: _v4, port: 5060, protocol: TransportProtocol.udp),
      ]);
    });
  });

  group('SipResolver — RFC 2782 weighting', () {
    test('weight-0 entries always come first within a priority group',
        () async {
      final r = _resolver(
        srv: {
          '_sip._udp.example.com': [
            const SrvRecord(priority: 10, weight: 50, port: 5060, target: 'b'),
            const SrvRecord(priority: 10, weight: 0, port: 5060, target: 'a'),
            const SrvRecord(priority: 10, weight: 50, port: 5060, target: 'c'),
          ],
        },
        a: {'a': [_v4], 'b': [_v4b], 'c': [_v6]},
      );
      final res = SipResolver(resolver: r, random: Random(0));
      for (var i = 0; i < 5; i++) {
        final out = await res.resolve(
          SipUri.parse('sip:example.com;transport=udp'),
        );
        // First entry must always be the weight-0 one ('a').
        expect(out.first.address, _v4);
      }
    });
  });

  group('Rejects non-sip schemes', () {
    test('tel: throws', () async {
      final r = _resolver();
      expect(
        () => _sipResolver(r).resolve(SipUri.parse('tel:+12025550100')),
        throwsArgumentError,
      );
    });
  });
}
