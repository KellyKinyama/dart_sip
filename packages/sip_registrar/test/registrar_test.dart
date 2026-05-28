import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:test/test.dart';

void main() {
  group('Registrar', () {
    late InMemoryLocationService loc;
    late DateTime now;
    late Registrar registrar;
    const parser = SipParser();

    setUp(() {
      loc = InMemoryLocationService();
      now = DateTime.utc(2026, 6, 1, 12);
      registrar = Registrar(
        locationService: loc,
        servedDomains: const {'sip.example.com'},
        clock: () => now,
        toTagGenerator: () => 'srv',
      );
    });

    SipResponse parseResp(Uint8List bytes) =>
        parser.parse(bytes) as SipResponse;

    test('REGISTER with no Contact returns 200 OK with current bindings',
        () async {
      // Seed one binding directly.
      await loc.upsert(
        Binding(
          aor: 'sip:alice@sip.example.com',
          contactUriKey: 'sip:alice@phone.example:5060',
          contact: NameAddr(
            uri: SipUri.parse('sip:alice@phone.example:5060'),
            hasAngleBrackets: true,
          ),
          callId: 'cid-seed',
          cseq: 1,
          expiresAt: now.add(const Duration(seconds: 600)),
        ),
      );
      final query = _register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'q-1',
        cseq: 1,
        contact: null,
      );
      final resp = parseResp(await registrar.handle(query));
      expect(resp.statusCode, 200);
      final contacts = resp.parseContacts();
      expect(contacts, hasLength(1));
      expect(contacts.single.expires, 600);
    });

    test('Fresh REGISTER creates a binding and echoes it back', () async {
      final req = _register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'cid-1',
        cseq: 1,
        contact: '<sip:alice@10.0.0.1:5060>',
        expiresHeader: 1800,
      );
      final resp = parseResp(await registrar.handle(req));
      expect(resp.statusCode, 200);
      expect(loc.totalBindings, 1);
      final contacts = resp.parseContacts();
      expect(contacts, hasLength(1));
      expect(contacts.single.uri.user, 'alice');
      expect(contacts.single.expires, 1800);
      expect(resp.parseTo().tag, 'srv');
    });

    test('Re-REGISTER refreshes expiry and bumps CSeq', () async {
      await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'cid-2',
        cseq: 1,
        contact: '<sip:alice@10.0.0.1:5060>',
        expiresHeader: 300,
      ));
      now = now.add(const Duration(seconds: 100));
      final resp = parseResp(await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'cid-2',
        cseq: 2,
        contact: '<sip:alice@10.0.0.1:5060>',
        expiresHeader: 1200,
      )));
      expect(resp.statusCode, 200);
      expect(loc.totalBindings, 1, reason: 'same binding replaced');
      expect(resp.parseContacts().single.expires, 1200);
    });

    test('Contact with expires=0 removes the binding', () async {
      await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'cid-3',
        cseq: 1,
        contact: '<sip:alice@10.0.0.1:5060>',
      ));
      expect(loc.totalBindings, 1);
      final resp = parseResp(await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'cid-3',
        cseq: 2,
        contact: '<sip:alice@10.0.0.1:5060>;expires=0',
      )));
      expect(resp.statusCode, 200);
      expect(loc.totalBindings, 0);
      expect(resp.parseContacts(), isEmpty);
    });

    test('Wildcard "*" with Expires:0 removes all bindings', () async {
      await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'cid-4a',
        cseq: 1,
        contact: '<sip:alice@10.0.0.1:5060>',
      ));
      await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'cid-4b',
        cseq: 1,
        contact: '<sip:alice@10.0.0.2:5060>',
      ));
      expect(loc.totalBindings, 2);
      final resp = parseResp(await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'cid-4z',
        cseq: 9,
        contact: '*',
        expiresHeader: 0,
      )));
      expect(resp.statusCode, 200);
      expect(loc.totalBindings, 0);
    });

    test('Wildcard without Expires:0 returns 400 Bad Request', () async {
      final resp = parseResp(await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'cid-5',
        cseq: 1,
        contact: '*',
        expiresHeader: 60,
      )));
      expect(resp.statusCode, 400);
    });

    test('Expires below Min-Expires returns 423 with Min-Expires header',
        () async {
      registrar = Registrar(
        locationService: loc,
        servedDomains: const {'sip.example.com'},
        clock: () => now,
        minExpires: 600,
      );
      final resp = parseResp(await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'cid-6',
        cseq: 1,
        contact: '<sip:alice@10.0.0.1:5060>;expires=30',
      )));
      expect(resp.statusCode, 423);
      expect(resp.firstHeader('min-expires')!.value().trim(), '600');
    });

    test('Same Call-ID with non-increasing CSeq returns 400', () async {
      await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'cid-7',
        cseq: 5,
        contact: '<sip:alice@10.0.0.1:5060>',
      ));
      final resp = parseResp(await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'cid-7',
        cseq: 5, // not strictly greater
        contact: '<sip:alice@10.0.0.1:5060>',
      )));
      expect(resp.statusCode, 400);
    });

    test('AOR outside served domains returns 404', () async {
      final resp = parseResp(await registrar.handle(_register(
        'sip:other.example.com',
        toUri: 'sip:alice@other.example.com',
        callId: 'cid-8',
        cseq: 1,
        contact: '<sip:alice@10.0.0.1:5060>',
      )));
      expect(resp.statusCode, 404);
    });

    test('Non-REGISTER method returns 405 with Allow', () async {
      final invite = _wireRequest(
        method: 'INVITE',
        ruri: 'sip:bob@sip.example.com',
        toUri: 'sip:bob@sip.example.com',
        callId: 'cid-9',
        cseq: 1,
        cseqMethod: 'INVITE',
      );
      final resp = parseResp(await registrar.handle(invite));
      expect(resp.statusCode, 405);
      expect(resp.firstHeader('allow')!.value().trim(), 'REGISTER');
    });

    test('expired bindings are excluded from query responses', () async {
      await loc.upsert(
        Binding(
          aor: 'sip:alice@sip.example.com',
          contactUriKey: 'sip:alice@old:5060',
          contact: NameAddr(
            uri: SipUri.parse('sip:alice@old:5060'),
            hasAngleBrackets: true,
          ),
          callId: 'old',
          cseq: 1,
          expiresAt: now.subtract(const Duration(seconds: 1)),
        ),
      );
      final resp = parseResp(await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'q-2',
        cseq: 1,
        contact: null,
      )));
      expect(resp.statusCode, 200);
      expect(resp.parseContacts(), isEmpty);
    });

    test('integrates with DigestChallenger: missing creds → 401', () async {
      registrar = Registrar(
        locationService: loc,
        servedDomains: const {'sip.example.com'},
        clock: () => now,
        authenticator: DigestChallenger(
          realm: 'sip.example.com',
          passwordLookup: (u, r) async => const Credentials.password('pw'),
        ),
      );
      final resp = parseResp(await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'a-1',
        cseq: 1,
        contact: '<sip:alice@10.0.0.1:5060>',
      )));
      expect(resp.statusCode, 401);
      final wa = resp.firstHeader('www-authenticate');
      expect(wa, isNotNull);
      expect(wa!.value(), startsWith('digest'));
      expect(loc.totalBindings, 0, reason: 'binding not added pre-auth');
    });

    test('integrates with DigestChallenger: valid creds → 200 + binding',
        () async {
      final challenger = DigestChallenger(
        realm: 'sip.example.com',
        passwordLookup: (u, r) async =>
            u == 'alice' ? const Credentials.password('pw') : null,
      );
      registrar = Registrar(
        locationService: loc,
        servedDomains: const {'sip.example.com'},
        clock: () => now,
        authenticator: challenger,
      );
      // First request: no creds → 401 challenge.
      final ch = parseResp(await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'a-2',
        cseq: 1,
        contact: '<sip:alice@10.0.0.1:5060>',
      ))).firstHeader('www-authenticate')!;
      final challenge = AuthHeader.parse(ch.value());
      final auth = DigestResponder().answer(
        challenge: challenge,
        method: 'REGISTER',
        digestUri: 'sip:sip.example.com',
        username: 'alice',
        password: 'pw',
      );
      final resp = parseResp(await registrar.handle(_register(
        'sip:sip.example.com',
        toUri: 'sip:alice@sip.example.com',
        callId: 'a-2',
        cseq: 2,
        contact: '<sip:alice@10.0.0.1:5060>',
        authorization: auth.toString(),
      )));
      expect(resp.statusCode, 200);
      expect(loc.totalBindings, 1);
    });
  });

  group('LocationService', () {
    test('sweep drops expired entries', () async {
      final loc = InMemoryLocationService();
      final now = DateTime.utc(2026, 6, 1);
      await loc.upsert(Binding(
        aor: 'sip:a@x',
        contactUriKey: 'sip:a@h:5060',
        contact:
            NameAddr(uri: SipUri.parse('sip:a@h:5060'), hasAngleBrackets: true),
        callId: 'c',
        cseq: 1,
        expiresAt: now.subtract(const Duration(seconds: 1)),
      ));
      await loc.upsert(Binding(
        aor: 'sip:a@x',
        contactUriKey: 'sip:a@h2:5060',
        contact: NameAddr(
            uri: SipUri.parse('sip:a@h2:5060'), hasAngleBrackets: true),
        callId: 'c',
        cseq: 2,
        expiresAt: now.add(const Duration(seconds: 60)),
      ));
      await loc.sweep(now);
      expect(loc.totalBindings, 1);
    });
  });
}

// ---------------- helpers ----------------

SipRequest _register(
  String ruri, {
  required String toUri,
  required String callId,
  required int cseq,
  required String? contact,
  int? expiresHeader,
  String? authorization,
}) =>
    _wireRequest(
      method: 'REGISTER',
      ruri: ruri,
      toUri: toUri,
      callId: callId,
      cseq: cseq,
      cseqMethod: 'REGISTER',
      contact: contact,
      expiresHeader: expiresHeader,
      authorization: authorization,
    );

SipRequest _wireRequest({
  required String method,
  required String ruri,
  required String toUri,
  required String callId,
  required int cseq,
  required String cseqMethod,
  String? contact,
  int? expiresHeader,
  String? authorization,
}) {
  final sb = StringBuffer()
    ..write('$method $ruri SIP/2.0\r\n')
    ..write('Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-$callId\r\n')
    ..write('Max-Forwards: 70\r\n')
    ..write('To: <$toUri>\r\n')
    ..write('From: <$toUri>;tag=ftag\r\n')
    ..write('Call-ID: $callId\r\n')
    ..write('CSeq: $cseq $cseqMethod\r\n');
  if (contact != null) {
    sb.write('Contact: $contact\r\n');
  }
  if (expiresHeader != null) {
    sb.write('Expires: $expiresHeader\r\n');
  }
  if (authorization != null) {
    sb.write('Authorization: $authorization\r\n');
  }
  sb.write('Content-Length: 0\r\n\r\n');
  return const SipParser().parse(
    Uint8List.fromList(utf8.encode(sb.toString())),
  ) as SipRequest;
}
