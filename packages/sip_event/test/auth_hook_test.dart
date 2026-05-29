import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_event/sip_event.dart';
import 'package:test/test.dart';

const _parser = SipParser();

DigestChallenger _challenger() => DigestChallenger(
  realm: 'sip.example.com',
  passwordLookup: (u, r) async => const Credentials.password('secret'),
);

SipRequest _req(String method, {String contentType = '', String body = ''}) {
  final hasBody = body.isNotEmpty;
  final sb = StringBuffer()
    ..write('$method sip:bob@example.com SIP/2.0\r\n')
    ..write('Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-x\r\n')
    ..write('Max-Forwards: 70\r\n')
    ..write('To: <sip:bob@example.com>\r\n')
    ..write('From: <sip:alice@example.com>;tag=ft\r\n')
    ..write('Call-ID: c-auth-$method\r\n')
    ..write('CSeq: 1 $method\r\n');
  if (method == 'SUBSCRIBE') sb.write('Event: presence\r\n');
  if (method == 'PUBLISH') sb.write('Event: presence\r\n');
  if (hasBody) sb.write('Content-Type: $contentType\r\n');
  final bytes = utf8.encode(body);
  sb.write('Content-Length: ${bytes.length}\r\n\r\n');
  final h = utf8.encode(sb.toString());
  final all = Uint8List(h.length + bytes.length)
    ..setRange(0, h.length, h)
    ..setRange(h.length, h.length + bytes.length, bytes);
  return _parser.parse(all) as SipRequest;
}

SipResponse _resp(Uint8List b) => _parser.parse(b) as SipResponse;

void main() {
  group('Auth hook', () {
    test(
      'SubscribeHandler returns 401 + WWW-Authenticate when missing creds',
      () async {
        final h = SubscribeHandler(
          registry: EventPackageRegistry()
            ..register(
              const StaticEventPackage(
                name: 'presence',
                defaultExpires: 3600,
                minExpires: 60,
                maxExpires: 7200,
              ),
            ),
          store: InMemorySubscriptionStore(),
          contact: '<sip:notifier@127.0.0.1:5060>',
          authenticator: _challenger(),
        );
        final out = await h.handle(_req('SUBSCRIBE'));
        expect(out.statusCode, 401);
        expect(_resp(out.wire).firstHeader('www-authenticate'), isNotNull);
      },
    );

    test('PublishHandler returns 401 when missing creds', () async {
      final h = PublishHandler(
        registry: EventPackageRegistry()
          ..register(
            const StaticEventPackage(
              name: 'presence',
              defaultExpires: 3600,
              minExpires: 60,
              maxExpires: 7200,
            ),
          ),
        store: InMemoryPublicationStore(),
        authenticator: _challenger(),
      );
      final out = await h.handle(
        _req('PUBLISH', contentType: 'application/pidf+xml', body: '<p/>'),
      );
      expect(out.statusCode, 401);
      expect(_resp(out.wire).firstHeader('www-authenticate'), isNotNull);
    });

    test('MessageHandler returns 401 when missing creds', () async {
      final h = MessageHandler(authenticator: _challenger());
      final out = await h.handle(
        _req('MESSAGE', contentType: 'text/plain', body: 'hi'),
      );
      expect(out.statusCode, 401);
      expect(_resp(out.wire).firstHeader('www-authenticate'), isNotNull);
    });

    test('proxy mode returns 407 + Proxy-Authenticate', () async {
      final h = MessageHandler(
        authenticator: _challenger(),
        authHeaderName: 'proxy-authorization',
      );
      final out = await h.handle(
        _req('MESSAGE', contentType: 'text/plain', body: 'hi'),
      );
      expect(out.statusCode, 407);
      expect(_resp(out.wire).firstHeader('proxy-authenticate'), isNotNull);
    });
  });
}
