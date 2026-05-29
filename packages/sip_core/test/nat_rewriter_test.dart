import 'package:sip_core/sip_core.dart';
import 'package:test/test.dart';

ViaHeader _via(String s) => ViaHeader.parseAll(s).single;

void main() {
  group('NatRewriter.applyRportReceived', () {
    test('stamps received when source host differs from Via host', () {
      final via = _via('SIP/2.0/UDP 10.0.0.5:5060;branch=z9hG4bK-abc');
      final out = NatRewriter.applyRportReceived(
        via,
        sourceHost: '203.0.113.7',
        sourcePort: 32011,
      );
      expect(out.received, '203.0.113.7');
      // Did not stamp rport (no rport= and not asked for).
      expect(out.params.has('rport'), isFalse);
    });

    test('honors rport request flag', () {
      final via = _via('SIP/2.0/UDP 10.0.0.5:5060;rport;branch=z9hG4bK-abc');
      final out = NatRewriter.applyRportReceived(
        via,
        sourceHost: '203.0.113.7',
        sourcePort: 32011,
      );
      expect(out.received, '203.0.113.7');
      expect(out.rport, 32011);
    });

    test('preserves all other params and their order', () {
      final via = _via(
        'SIP/2.0/UDP 10.0.0.5:5060;branch=z9hG4bK-abc;rport;ttl=64',
      );
      final out = NatRewriter.applyRportReceived(
        via,
        sourceHost: '203.0.113.7',
        sourcePort: 32011,
      );
      final keys = out.params.entries.map((e) => e.key).toList();
      expect(keys, containsAllInOrder(['branch', 'rport', 'ttl']));
      expect(out.params['ttl'], '64');
      expect(out.params['branch'], 'z9hG4bK-abc');
    });

    test('no-op when source matches Via verbatim and no rport asked', () {
      final via = _via('SIP/2.0/UDP 203.0.113.7:5060;branch=z9hG4bK-abc');
      final out = NatRewriter.applyRportReceived(
        via,
        sourceHost: '203.0.113.7',
        sourcePort: 5060,
      );
      expect(identical(via, out), isTrue);
    });

    test('idempotent: a second call with same source changes nothing', () {
      final via = _via('SIP/2.0/UDP 10.0.0.5:5060;rport;branch=z9hG4bK-abc');
      final once = NatRewriter.applyRportReceived(
        via,
        sourceHost: '203.0.113.7',
        sourcePort: 32011,
      );
      final twice = NatRewriter.applyRportReceived(
        once,
        sourceHost: '203.0.113.7',
        sourcePort: 32011,
      );
      // Same wire-string representation.
      expect(twice.params.toString(), once.params.toString());
    });

    test('IPv6 brackets do not confuse the host match', () {
      final via = _via('SIP/2.0/UDP [2001:db8::1]:5060;branch=z9hG4bK-abc');
      final out = NatRewriter.applyRportReceived(
        via,
        sourceHost: '2001:db8::1',
        sourcePort: 5060,
      );
      expect(identical(via, out), isTrue);
    });
  });

  group('NatRewriter.rewriteContactToSource', () {
    test('replaces host and port, preserves user and scheme', () {
      final c = NameAddr.parse('<sip:alice@10.0.0.5:5060>');
      final out = NatRewriter.rewriteContactToSource(
        c,
        sourceHost: '203.0.113.7',
        sourcePort: 32011,
      );
      expect(out.uri.host, '203.0.113.7');
      expect(out.uri.port, 32011);
      expect(out.uri.user, 'alice');
      expect(out.uri.scheme, 'sip');
    });

    test('preserves uri params (e.g. transport=tcp)', () {
      final c = NameAddr.parse('<sip:alice@10.0.0.5:5060;transport=tcp>');
      final out = NatRewriter.rewriteContactToSource(
        c,
        sourceHost: '203.0.113.7',
        sourcePort: 32011,
      );
      expect(out.uri.params['transport'], 'tcp');
    });

    test('no-op when contact already points at source', () {
      final c = NameAddr.parse('<sip:alice@203.0.113.7:32011>');
      final out = NatRewriter.rewriteContactToSource(
        c,
        sourceHost: '203.0.113.7',
        sourcePort: 32011,
      );
      expect(identical(c, out), isTrue);
    });
  });

  group('NatRewriter.classify', () {
    test('un-NATted when source and Via agree', () {
      final via = _via('SIP/2.0/UDP 203.0.113.7:5060;branch=z9hG4bK-x');
      final v = NatRewriter.classify(
        via,
        sourceHost: '203.0.113.7',
        sourcePort: 5060,
      );
      expect(v, NatVerdict.unNatted);
    });

    test('symmetricRequested when peer set ;rport (valueless)', () {
      final via = _via('SIP/2.0/UDP 10.0.0.5:5060;rport;branch=z9hG4bK-x');
      final v = NatRewriter.classify(
        via,
        sourceHost: '203.0.113.7',
        sourcePort: 32011,
      );
      expect(v, NatVerdict.symmetricRequested);
    });

    test('detectedAsymmetric when host disagrees and no rport asked', () {
      final via = _via('SIP/2.0/UDP 10.0.0.5:5060;branch=z9hG4bK-x');
      final v = NatRewriter.classify(
        via,
        sourceHost: '203.0.113.7',
        sourcePort: 32011,
      );
      expect(v, NatVerdict.detectedAsymmetric);
    });
  });
}
