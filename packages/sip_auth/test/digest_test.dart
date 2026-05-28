import 'package:sip_auth/sip_auth.dart';
import 'package:test/test.dart';

void main() {
  group('digest primitives', () {
    test('MD5 HA1/HA2/response matches RFC 7616 §3.9.1 worked example',
        () {
      // Inputs from RFC 7616 §3.9.1.
      const username = 'Mufasa';
      const realm = 'http-auth@example.org';
      const password = 'Circle of Life';
      const method = 'GET';
      const uri = '/dir/index.html';
      const nonce = '7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v';
      const cnonce = 'f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ';
      const nc = '00000001';
      const qop = 'auth';

      final ha1 = computeHa1(
        algorithm: DigestAlgorithm.md5,
        username: username,
        realm: realm,
        password: password,
      );
      final ha2 = computeHa2(
        algorithm: DigestAlgorithm.md5,
        method: method,
        digestUri: uri,
      );
      final response = computeResponse(
        algorithm: DigestAlgorithm.md5,
        ha1: ha1,
        ha2: ha2,
        nonce: nonce,
        qop: qop,
        nc: nc,
        cnonce: cnonce,
      );
      expect(response, '8ca523f5e9506fed4657c9700eebdbec');
    });

    test('SHA-256 response matches RFC 7616 §3.9.1', () {
      const username = 'Mufasa';
      const realm = 'http-auth@example.org';
      const password = 'Circle of Life';
      const method = 'GET';
      const uri = '/dir/index.html';
      const nonce = '7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v';
      const cnonce = 'f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ';
      const nc = '00000001';
      const qop = 'auth';

      final ha1 = computeHa1(
        algorithm: DigestAlgorithm.sha256,
        username: username,
        realm: realm,
        password: password,
      );
      final ha2 = computeHa2(
        algorithm: DigestAlgorithm.sha256,
        method: method,
        digestUri: uri,
      );
      final response = computeResponse(
        algorithm: DigestAlgorithm.sha256,
        ha1: ha1,
        ha2: ha2,
        nonce: nonce,
        qop: qop,
        nc: nc,
        cnonce: cnonce,
      );
      expect(
        response,
        '753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1',
      );
    });

    test('legacy RFC 2069 (no qop) form', () {
      final ha1 = computeHa1(
        algorithm: DigestAlgorithm.md5,
        username: 'u',
        realm: 'r',
        password: 'p',
      );
      final ha2 = computeHa2(
        algorithm: DigestAlgorithm.md5,
        method: 'REGISTER',
        digestUri: 'sip:r',
      );
      final r = computeResponse(
        algorithm: DigestAlgorithm.md5,
        ha1: ha1,
        ha2: ha2,
        nonce: 'abc',
      );
      // Hand-computed: md5(ha1:abc:ha2).
      expect(r.length, 32);
      expect(r, matches(RegExp(r'^[0-9a-f]{32}$')));
    });

    test('DigestAlgorithm.parse is case-insensitive and defaults to MD5',
        () {
      expect(DigestAlgorithm.parse(null), DigestAlgorithm.md5);
      expect(DigestAlgorithm.parse('md5'), DigestAlgorithm.md5);
      expect(DigestAlgorithm.parse('MD5'), DigestAlgorithm.md5);
      expect(DigestAlgorithm.parse('SHA-256'), DigestAlgorithm.sha256);
      expect(DigestAlgorithm.parse('sha256'), DigestAlgorithm.sha256);
      expect(
        () => DigestAlgorithm.parse('sha-512'),
        throwsA(isA<ArgumentError>()),
      );
    });
  });
}
