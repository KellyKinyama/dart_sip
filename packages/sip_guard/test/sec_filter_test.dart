@Tags(['unit'])
library;

import 'package:sip_guard/sip_guard.dart';
import 'package:test/test.dart';

void main() {
  group('SecFilter', () {
    test('empty filter allows everything', () {
      final f = SecFilter();
      expect(f.isEmpty, isTrue);
      expect(
        f.check(sourceIp: '1.2.3.4', fromUri: 'sip:a@x', fromDomain: 'x'),
        isA<SecAllow>(),
      );
    });

    test('deny source IP', () {
      final f = SecFilter(denySourceIps: const {'10.0.0.1'});
      final d = f.check(sourceIp: '10.0.0.1') as SecDenied;
      expect(d.reason, SecDenyReason.sourceIpDenied);
      expect(d.detail, '10.0.0.1');
      expect(f.check(sourceIp: '10.0.0.2'), isA<SecAllow>());
    });

    test('non-empty allow list is enforced', () {
      final f = SecFilter(allowSourceIps: const {'10.0.0.1'});
      expect(f.check(sourceIp: '10.0.0.1'), isA<SecAllow>());
      final d = f.check(sourceIp: '10.0.0.2') as SecDenied;
      expect(d.reason, SecDenyReason.sourceIpNotAllowed);
    });

    test('deny rule trumps allow list', () {
      final f = SecFilter(
        allowSourceIps: const {'10.0.0.1'},
        denySourceIps: const {'10.0.0.1'},
      );
      final d = f.check(sourceIp: '10.0.0.1') as SecDenied;
      expect(d.reason, SecDenyReason.sourceIpDenied);
    });

    test('deny From-domain exact match (case-insensitive)', () {
      final f = SecFilter(denyFromDomains: const {'evil.example'});
      final d = f.check(fromDomain: 'Evil.Example') as SecDenied;
      expect(d.reason, SecDenyReason.fromDomainDenied);
    });

    test('deny From-domain suffix', () {
      final f = SecFilter(denyFromDomainSuffixes: const {'evil.example'});
      expect(f.check(fromDomain: 'foo.evil.example'), isA<SecDenied>());
      expect(f.check(fromDomain: 'evil.example'), isA<SecDenied>());
      expect(f.check(fromDomain: 'good.example'), isA<SecAllow>());
      expect(
        f.check(fromDomain: 'notevil.example'),
        isA<SecAllow>(),
      ); // suffix must be on a dot boundary
    });

    test('deny From-URI', () {
      final f = SecFilter(denyFromUris: const {'sip:spam@bad.example'});
      expect(f.check(fromUri: 'sip:Spam@Bad.example'), isA<SecDenied>());
    });

    test('deny User-Agent regex', () {
      final f = SecFilter(
        denyUserAgentPatterns: [RegExp(r'sipvicious', caseSensitive: false)],
      );
      final d =
          f.check(userAgent: 'friendly-scanner SIPVicious 0.3') as SecDenied;
      expect(d.reason, SecDenyReason.userAgentDenied);
      expect(f.check(userAgent: 'PolycomVVX'), isA<SecAllow>());
    });

    test('rules with null inputs are skipped', () {
      final f = SecFilter(
        denySourceIps: const {'10.0.0.1'},
        denyFromDomains: const {'evil.example'},
      );
      expect(f.check(), isA<SecAllow>());
    });
  });
}
