import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:test/test.dart';

const _realm = 'sip.example.com';
const _parser = SipParser();

SipRequest _register({
  required String aorUser,
  required int cseq,
  String contact = '<sip:dev@10.0.0.1:5060>',
  String? authorization,
}) {
  final b = StringBuffer()
    ..write('REGISTER sip:$_realm SIP/2.0\r\n')
    ..write('Via: SIP/2.0/UDP 10.0.0.1:5060;branch=z9hG4bK-$cseq\r\n')
    ..write('Max-Forwards: 70\r\n')
    ..write('To: <sip:$aorUser@$_realm>\r\n')
    ..write('From: <sip:$aorUser@$_realm>;tag=f\r\n')
    ..write('Call-ID: policy-call\r\n')
    ..write('CSeq: $cseq REGISTER\r\n')
    ..write('Contact: $contact\r\n')
    ..write('Expires: 600\r\n');
  if (authorization != null) b.write('Authorization: $authorization\r\n');
  b.write('Content-Length: 0\r\n\r\n');
  return _parser.parse(Uint8List.fromList(utf8.encode(b.toString())))
      as SipRequest;
}

SipResponse _parse(Uint8List bytes) => _parser.parse(bytes) as SipResponse;

void main() {
  group('authenticated user must own the AOR', () {
    late InMemoryLocationService loc;
    final responder = DigestResponder();
    const passwords = {'alice': 'a-pw', 'bob': 'b-pw'};
    final challenger = DigestChallenger(
      realm: _realm,
      passwordLookup: (user, realm) async {
        final password = passwords[user];
        return password == null ? null : Credentials.password(password);
      },
    );

    setUp(() => loc = InMemoryLocationService());

    // REGISTER [aorUser]'s AOR, answering the challenge as [authUser].
    Future<SipResponse> registerAs(
      Registrar registrar, {
      required String aorUser,
      required String authUser,
      required String password,
    }) async {
      final challenge = _parse(
        await registrar.handle(_register(aorUser: aorUser, cseq: 1)),
      ).parseWwwAuthenticates().single;
      final auth = responder.answer(
        challenge: challenge,
        method: 'REGISTER',
        digestUri: 'sip:$_realm',
        username: authUser,
        password: password,
      );
      return _parse(
        await registrar.handle(
          _register(aorUser: aorUser, cseq: 2, authorization: '$auth'),
        ),
      );
    }

    test('valid credentials for another user get 403 and no binding', () async {
      final registrar = Registrar(
        locationService: loc,
        servedDomains: const {_realm},
        authenticator: challenger,
      );

      final rsp = await registerAs(
        registrar,
        aorUser: 'alice',
        authUser: 'bob',
        password: 'b-pw',
      );

      expect(rsp.statusCode, 403);
      expect(loc.totalBindings, 0);
    });

    test('the owner registers normally', () async {
      final registrar = Registrar(
        locationService: loc,
        servedDomains: const {_realm},
        authenticator: challenger,
      );

      final rsp = await registerAs(
        registrar,
        aorUser: 'alice',
        authUser: 'alice',
        password: 'a-pw',
      );

      expect(rsp.statusCode, 200);
      expect(loc.totalBindings, 1);
    });

    test('authorizeAor can grant a user other AORs', () async {
      final registrar = Registrar(
        locationService: loc,
        servedDomains: const {_realm},
        authenticator: challenger,
        authorizeAor: (username, toUri) =>
            username == 'bob' || username == toUri.user,
      );

      final rsp = await registerAs(
        registrar,
        aorUser: 'alice',
        authUser: 'bob',
        password: 'b-pw',
      );

      expect(rsp.statusCode, 200);
    });
  });

  group('RegistrationPolicy', () {
    late InMemoryLocationService loc;
    setUp(() => loc = InMemoryLocationService());

    test('a rejection is sent instead of applying the REGISTER', () async {
      final registrar = Registrar(
        locationService: loc,
        servedDomains: const {_realm},
        policy: (_) => const RegistrationRejection(403, 'Device Limit'),
      );

      final rsp = _parse(
        await registrar.handle(_register(aorUser: 'alice', cseq: 1)),
      );

      expect(rsp.statusCode, 403);
      expect(rsp.reasonPhrase, 'Device Limit');
      expect(loc.totalBindings, 0);
    });

    test('sees only new contacts and the live bindings', () async {
      final attempts = <RegistrationAttempt>[];
      final registrar = Registrar(
        locationService: loc,
        servedDomains: const {_realm},
        policy: (a) {
          attempts.add(a);
          return null;
        },
      );

      await registrar.handle(
        _register(aorUser: 'alice', cseq: 1, contact: '<sip:a@10.0.0.1>'),
      );
      // Refresh the same contact and add a second one.
      await registrar.handle(
        _register(
          aorUser: 'alice',
          cseq: 2,
          contact: '<sip:a@10.0.0.1>, <sip:b@10.0.0.2>',
        ),
      );

      expect(attempts, hasLength(2));
      expect(attempts[0].newContacts.map((c) => c.uri.user), ['a']);
      expect(attempts[0].liveBindings, isEmpty);
      expect(attempts[1].newContacts.map((c) => c.uri.user), ['b']);
      expect(attempts[1].liveBindings, hasLength(1));
      expect(attempts[1].aor, 'sip:alice@$_realm');
      expect(attempts[1].authenticatedUser, isNull);
      expect(loc.totalBindings, 2);
    });
  });
}
