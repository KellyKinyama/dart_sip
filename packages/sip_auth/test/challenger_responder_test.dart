import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:test/test.dart';

void main() {
  group('Digest challenger / responder roundtrip', () {
    const realm = 'sip.example.com';
    const username = 'alice';
    const password = 's3cret';

    Future<Credentials?> lookup(String u, String r) async {
      if (u == username && r == realm) {
        return const Credentials.password(password);
      }
      return null;
    }

    SipRequest buildRegister({AuthHeader? auth}) {
      final hdrs = StringBuffer()
        ..write('REGISTER sip:sip.example.com SIP/2.0\r\n')
        ..write('Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-1\r\n')
        ..write('Max-Forwards: 70\r\n')
        ..write('To: <sip:alice@sip.example.com>\r\n')
        ..write('From: <sip:alice@sip.example.com>;tag=a\r\n')
        ..write('Call-ID: cid-1\r\n')
        ..write('CSeq: 1 REGISTER\r\n')
        ..write('Contact: <sip:alice@127.0.0.1:6001>\r\n');
      if (auth != null) {
        hdrs.write('Authorization: $auth\r\n');
      }
      hdrs.write('Content-Length: 0\r\n\r\n');
      return const SipParser().parse(
        Uint8List.fromList(utf8.encode(hdrs.toString())),
      ) as SipRequest;
    }

    test('missing credentials → AuthResult.missing', () async {
      final c = DigestChallenger(realm: realm, passwordLookup: lookup);
      final v = await c.verifyRequest(buildRegister());
      expect(v.result, AuthResult.missing);
      expect(v.authenticated, isFalse);
    });

    test('valid credentials round-trip (MD5/qop=auth)', () async {
      final challenger = DigestChallenger(
        realm: realm,
        passwordLookup: lookup,
      );
      final challenge = challenger.buildChallenge();
      final responder = DigestResponder();
      final auth = responder.answer(
        challenge: challenge,
        method: 'REGISTER',
        digestUri: 'sip:sip.example.com',
        username: username,
        password: password,
      );
      final v = await challenger.verifyRequest(buildRegister(auth: auth));
      expect(v.result, AuthResult.ok);
      expect(v.username, username);
      expect(v.realm, realm);
    });

    test('valid credentials round-trip (SHA-256/qop=auth)', () async {
      final challenger = DigestChallenger(
        realm: realm,
        passwordLookup: lookup,
        algorithm: DigestAlgorithm.sha256,
      );
      final challenge = challenger.buildChallenge();
      final auth = DigestResponder().answer(
        challenge: challenge,
        method: 'REGISTER',
        digestUri: 'sip:sip.example.com',
        username: username,
        password: password,
      );
      final v = await challenger.verifyRequest(buildRegister(auth: auth));
      expect(v.result, AuthResult.ok);
    });

    test('wrong password → badCredentials', () async {
      final challenger = DigestChallenger(
        realm: realm,
        passwordLookup: lookup,
      );
      final challenge = challenger.buildChallenge();
      final auth = DigestResponder().answer(
        challenge: challenge,
        method: 'REGISTER',
        digestUri: 'sip:sip.example.com',
        username: username,
        password: 'wrong',
      );
      final v = await challenger.verifyRequest(buildRegister(auth: auth));
      expect(v.result, AuthResult.badCredentials);
      expect(v.username, username);
    });

    test('unknown user → badCredentials', () async {
      final challenger = DigestChallenger(
        realm: realm,
        passwordLookup: lookup,
      );
      final challenge = challenger.buildChallenge();
      final auth = DigestResponder().answer(
        challenge: challenge,
        method: 'REGISTER',
        digestUri: 'sip:sip.example.com',
        username: 'mallory',
        password: 'anything',
      );
      final v = await challenger.verifyRequest(buildRegister(auth: auth));
      expect(v.result, AuthResult.badCredentials);
    });

    test('replayed nc → badCredentials on second use', () async {
      final challenger = DigestChallenger(
        realm: realm,
        passwordLookup: lookup,
      );
      final challenge = challenger.buildChallenge();
      // Reuse the same responder so we can force the same nc twice.
      final responder = DigestResponder();
      final first = responder.answer(
        challenge: challenge,
        method: 'REGISTER',
        digestUri: 'sip:sip.example.com',
        username: username,
        password: password,
      );
      final v1 = await challenger.verifyRequest(buildRegister(auth: first));
      expect(v1.result, AuthResult.ok);

      // Re-send exactly the same Authorization header → nc=00000001 again.
      final v2 = await challenger.verifyRequest(buildRegister(auth: first));
      expect(v2.result, AuthResult.badCredentials);
    });

    test('unknown nonce → stale verdict', () async {
      final challenger = DigestChallenger(
        realm: realm,
        passwordLookup: lookup,
      );
      // Forge a challenge whose nonce was never minted by this challenger.
      final forged = AuthHeader(
        scheme: 'digest',
        params: SipParams.fromEntries(const [
          MapEntry('realm', realm),
          MapEntry('nonce', 'not-minted-here'),
          MapEntry('algorithm', 'MD5'),
          MapEntry('qop', 'auth'),
        ]),
      );
      final auth = DigestResponder().answer(
        challenge: forged,
        method: 'REGISTER',
        digestUri: 'sip:sip.example.com',
        username: username,
        password: password,
      );
      final v = await challenger.verifyRequest(buildRegister(auth: auth));
      expect(v.result, AuthResult.stale);
    });

    test('proxy-authorization header path', () async {
      final challenger = DigestChallenger(
        realm: realm,
        passwordLookup: lookup,
      );
      final challenge = challenger.buildChallenge();
      final auth = DigestResponder().answer(
        challenge: challenge,
        method: 'INVITE',
        digestUri: 'sip:bob@example.com',
        username: username,
        password: password,
      );
      // Build a request with Proxy-Authorization instead of Authorization.
      final hdrs = StringBuffer()
        ..write('INVITE sip:bob@example.com SIP/2.0\r\n')
        ..write('Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-2\r\n')
        ..write('Max-Forwards: 70\r\n')
        ..write('To: <sip:bob@example.com>\r\n')
        ..write('From: <sip:alice@sip.example.com>;tag=a\r\n')
        ..write('Call-ID: cid-2\r\n')
        ..write('CSeq: 1 INVITE\r\n')
        ..write('Proxy-Authorization: $auth\r\n')
        ..write('Content-Length: 0\r\n\r\n');
      final req = const SipParser().parse(
        Uint8List.fromList(utf8.encode(hdrs.toString())),
      ) as SipRequest;
      final v = await challenger.verifyRequest(
        req,
        headerName: 'proxy-authorization',
      );
      expect(v.result, AuthResult.ok);
    });

    test('challenge with stale=true is rendered on the wire', () {
      final c = DigestChallenger(realm: realm, passwordLookup: lookup);
      final challenge = c.buildChallenge(stale: true);
      final s = challenge.toString();
      expect(s, startsWith('digest '));
      expect(s, contains('stale=true'));
      expect(s, contains('realm="$realm"'));
    });
  });
}
