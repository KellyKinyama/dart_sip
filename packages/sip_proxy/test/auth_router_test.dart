@Tags(['unit'])
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _parser = SipParser();

InboundSipMessage _inbound(String wire) {
  final crlf = wire.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n');
  return InboundSipMessage(
    message: _parser.parse(Uint8List.fromList(crlf.codeUnits)),
    source: Endpoint(
      address: InternetAddress('127.0.0.1'),
      port: 5070,
      protocol: TransportProtocol.udp,
    ),
    local: Endpoint(
      address: InternetAddress('127.0.0.1'),
      port: 5060,
      protocol: TransportProtocol.udp,
    ),
    receivedAt: DateTime.utc(2026),
  );
}

String _invite({
  String? authHeader,
  String? proxyAuthHeader,
  String method = 'INVITE',
}) =>
    '$method sip:bob@proxy.example SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKuac01\r\n'
    'Max-Forwards: 70\r\n'
    'To: Bob <sip:bob@proxy.example>\r\n'
    'From: Alice <sip:alice@proxy.example>;tag=alice-tag\r\n'
    'Call-ID: auth-1\r\n'
    'CSeq: 1 $method\r\n'
    '${authHeader == null ? '' : 'Authorization: $authHeader\r\n'}'
    '${proxyAuthHeader == null ? '' : 'Proxy-Authorization: $proxyAuthHeader\r\n'}'
    'Content-Length: 0\r\n\r\n';

class _RecordingRouter implements Router {
  int calls = 0;
  @override
  Future<List<RoutingAction>> route(InboundSipMessage message) async {
    calls += 1;
    return const [DropAction('inner-called')];
  }
}

DigestChallenger _challenger({
  String realm = 'proxy.example',
  Map<String, String> users = const {'alice': 'secret'},
}) => DigestChallenger(
  realm: realm,
  passwordLookup: (u, r) async =>
      users.containsKey(u) ? Credentials.password(users[u]!) : null,
);

void main() {
  group('AuthRouter (proxy mode)', () {
    test('missing credentials -> 407 with Proxy-Authenticate', () async {
      final inner = _RecordingRouter();
      final r = AuthRouter(inner: inner, challenger: _challenger());
      final out = await r.route(_inbound(_invite()));
      expect(inner.calls, 0);
      final reply = out.single as ReplyAction;
      expect(reply.statusCode, 407);
      final parsed = _parser.parse(reply.bytes) as SipResponse;
      expect(parsed.statusCode, 407);
      expect(parsed.firstHeader('proxy-authenticate'), isNotNull);
      expect(parsed.firstHeader('www-authenticate'), isNull);
    });

    test('valid credentials -> delegates to inner', () async {
      final challenger = _challenger();
      final inner = _RecordingRouter();
      final r = AuthRouter(inner: inner, challenger: challenger);

      // First request: get the challenge.
      final challengeReply =
          (await r.route(_inbound(_invite()))).single as ReplyAction;
      final challengeResp = _parser.parse(challengeReply.bytes) as SipResponse;
      final challenge = AuthHeader.parse(
        challengeResp.firstHeader('proxy-authenticate')!.value(),
      );

      // Compute a valid response with the responder helper.
      final responder = DigestResponder();
      final cred = responder.answer(
        challenge: challenge,
        method: 'INVITE',
        digestUri: 'sip:bob@proxy.example',
        username: 'alice',
        password: 'secret',
      );

      final out = await r.route(
        _inbound(_invite(proxyAuthHeader: cred.toString())),
      );
      expect(inner.calls, 1);
      expect(out.single, isA<DropAction>());
    });

    test('wrong password -> 407 again', () async {
      final challenger = _challenger();
      final inner = _RecordingRouter();
      final r = AuthRouter(inner: inner, challenger: challenger);
      final challengeReply =
          (await r.route(_inbound(_invite()))).single as ReplyAction;
      final challenge = AuthHeader.parse(
        (_parser.parse(challengeReply.bytes) as SipResponse)
            .firstHeader('proxy-authenticate')!
            .value(),
      );
      final cred = DigestResponder().answer(
        challenge: challenge,
        method: 'INVITE',
        digestUri: 'sip:bob@proxy.example',
        username: 'alice',
        password: 'wrong-password',
      );
      final out = await r.route(
        _inbound(_invite(proxyAuthHeader: cred.toString())),
      );
      expect(inner.calls, 0);
      expect((out.single as ReplyAction).statusCode, 407);
    });

    test('ACK and CANCEL bypass the challenge', () async {
      final inner = _RecordingRouter();
      final r = AuthRouter(inner: inner, challenger: _challenger());
      await r.route(_inbound(_invite(method: 'ACK')));
      await r.route(_inbound(_invite(method: 'CANCEL')));
      expect(inner.calls, 2);
    });

    test('responses bypass the router', () async {
      final inner = _RecordingRouter();
      final r = AuthRouter(inner: inner, challenger: _challenger());
      const response =
          'SIP/2.0 200 OK\r\n'
          'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKx\r\n'
          'From: Alice <sip:alice@proxy.example>;tag=a\r\n'
          'To: Bob <sip:bob@proxy.example>;tag=b\r\n'
          'Call-ID: auth-resp\r\n'
          'CSeq: 1 INVITE\r\n'
          'Content-Length: 0\r\n\r\n';
      await r.route(_inbound(response));
      expect(inner.calls, 1);
    });
  });

  group('AuthRouter (endpoint mode)', () {
    test('issues WWW-Authenticate 401 on missing credentials', () async {
      final inner = _RecordingRouter();
      final r = AuthRouter(
        inner: inner,
        challenger: _challenger(),
        mode: AuthChallengeMode.endpoint,
      );
      final out = await r.route(_inbound(_invite()));
      final reply = out.single as ReplyAction;
      expect(reply.statusCode, 401);
      final parsed = _parser.parse(reply.bytes) as SipResponse;
      expect(parsed.firstHeader('www-authenticate'), isNotNull);
      expect(parsed.firstHeader('proxy-authenticate'), isNull);
    });
  });
}
