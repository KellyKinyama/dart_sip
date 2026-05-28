// Integration test for digest-protected REGISTER: an unauthenticated
// request gets 401 with a fresh nonce, and the same UA's follow-up
// REGISTER carrying a correct Authorization gets 200 and lands in
// the location service.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _parser = SipParser();

Endpoint _ep(String host, int port) => Endpoint(
  address: InternetAddress(host),
  port: port,
  protocol: TransportProtocol.udp,
);

InboundSipMessage _inbound(
  String wire, {
  required Endpoint source,
  required Endpoint local,
}) =>
    InboundSipMessage(
      message: _parser.parse(Uint8List.fromList(utf8.encode(wire))),
      source: source,
      local: local,
      receivedAt: DateTime.now(),
    );

String _registerWire({
  required String callId,
  required int cseq,
  required String branch,
  String? authorization,
}) {
  final h = StringBuffer()
    ..write('REGISTER sip:sip.example.com SIP/2.0\r\n')
    ..write('Via: SIP/2.0/UDP 127.0.0.1:6001;branch=$branch\r\n')
    ..write('Max-Forwards: 70\r\n')
    ..write('To: <sip:alice@sip.example.com>\r\n')
    ..write('From: <sip:alice@sip.example.com>;tag=a\r\n')
    ..write('Call-ID: $callId\r\n')
    ..write('CSeq: $cseq REGISTER\r\n')
    ..write('Contact: <sip:alice@10.0.0.1:5060>\r\n')
    ..write('Expires: 600\r\n');
  if (authorization != null) {
    h.write('Authorization: $authorization\r\n');
  }
  h.write('Content-Length: 0\r\n\r\n');
  return h.toString();
}

class _SentDatagram {
  _SentDatagram(this.bytes, this.destination);
  final List<int> bytes;
  final Endpoint destination;
}

class _FakeTransport implements SipTransport {
  _FakeTransport({required Endpoint local}) : _local = local;

  final Endpoint _local;
  final _incoming = StreamController<InboundSipMessage>.broadcast();
  final _events = StreamController<TransportEvent>.broadcast();
  final List<_SentDatagram> sent = <_SentDatagram>[];

  void deliver(InboundSipMessage msg) => _incoming.add(msg);

  @override
  Endpoint get localEndpoint => _local;
  @override
  Stream<InboundSipMessage> get incoming => _incoming.stream;
  @override
  Stream<TransportEvent> get events => _events.stream;
  @override
  Future<void> start() async {}
  @override
  Future<void> close() async {
    if (!_incoming.isClosed) await _incoming.close();
    if (!_events.isClosed) await _events.close();
  }

  @override
  Future<void> send(List<int> bytes, Endpoint destination) async {
    sent.add(_SentDatagram(bytes, destination));
  }
}

void main() {
  group('Registrar — Digest auth', () {
    const realm = 'sip.example.com';
    const username = 'alice';
    const password = 's3cret';

    test(
      'unauth REGISTER → 401; re-REGISTER with credentials → 200',
      () async {
        final transport = _FakeTransport(local: _ep('127.0.0.1', 5060));
        final loc = InMemoryLocationService();
        final challenger = DigestChallenger(
          realm: realm,
          passwordLookup: (u, r) async {
            if (u == username && r == realm) {
              return const Credentials.password(password);
            }
            return null;
          },
        );
        final registrar = Registrar(
          locationService: loc,
          servedDomains: const {realm},
          authenticator: challenger,
        );
        final runner = RegistrarRunner(
          transport: transport,
          registrar: registrar,
        );
        await runner.start();
        addTearDown(() async {
          await runner.stop();
          await transport.close();
        });

        // ---- 1) Unauth REGISTER → 401 ----
        transport.deliver(
          _inbound(
            _registerWire(
              callId: 'auth-1',
              cseq: 1,
              branch: 'z9hG4bK-noauth',
            ),
            source: _ep('127.0.0.1', 6001),
            local: _ep('127.0.0.1', 5060),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(transport.sent, hasLength(1));
        final challengeResp = _parser
                .parse(Uint8List.fromList(transport.sent.single.bytes))
            as SipResponse;
        expect(challengeResp.statusCode, 401);
        expect(loc.totalBindings, 0, reason: 'no binding before auth');

        final wwwAuth = challengeResp.firstHeader('www-authenticate');
        expect(wwwAuth, isNotNull);
        final challenge = AuthHeader.parse(wwwAuth!.value());
        expect(challenge.scheme, 'digest');
        expect(challenge.params['realm'], realm);

        // ---- 2) Authed REGISTER → 200 ----
        final auth = DigestResponder().answer(
          challenge: challenge,
          method: 'REGISTER',
          digestUri: 'sip:sip.example.com',
          username: username,
          password: password,
        );
        transport.deliver(
          _inbound(
            _registerWire(
              callId: 'auth-1',
              cseq: 2,
              branch: 'z9hG4bK-auth',
              authorization: auth.toString(),
            ),
            source: _ep('127.0.0.1', 6001),
            local: _ep('127.0.0.1', 5060),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(transport.sent, hasLength(2));
        final okResp = _parser
                .parse(Uint8List.fromList(transport.sent[1].bytes))
            as SipResponse;
        expect(okResp.statusCode, 200);
        expect(loc.totalBindings, 1);
      },
    );

    test('REGISTER with wrong password → 401 (not 403)', () async {
      final transport = _FakeTransport(local: _ep('127.0.0.1', 5060));
      final loc = InMemoryLocationService();
      final challenger = DigestChallenger(
        realm: realm,
        passwordLookup: (u, r) async =>
            const Credentials.password(password),
      );
      final registrar = Registrar(
        locationService: loc,
        servedDomains: const {realm},
        authenticator: challenger,
      );
      final runner =
          RegistrarRunner(transport: transport, registrar: registrar);
      await runner.start();
      addTearDown(() async {
        await runner.stop();
        await transport.close();
      });

      transport.deliver(
        _inbound(
          _registerWire(
            callId: 'auth-2',
            cseq: 1,
            branch: 'z9hG4bK-noauth-2',
          ),
          source: _ep('127.0.0.1', 6001),
          local: _ep('127.0.0.1', 5060),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      final challengeResp = _parser
              .parse(Uint8List.fromList(transport.sent.single.bytes))
          as SipResponse;
      final challenge =
          AuthHeader.parse(challengeResp.firstHeader('www-authenticate')!
              .value());

      final wrongAuth = DigestResponder().answer(
        challenge: challenge,
        method: 'REGISTER',
        digestUri: 'sip:sip.example.com',
        username: username,
        password: 'WRONG',
      );
      transport.deliver(
        _inbound(
          _registerWire(
            callId: 'auth-2',
            cseq: 2,
            branch: 'z9hG4bK-wrong',
            authorization: wrongAuth.toString(),
          ),
          source: _ep('127.0.0.1', 6001),
          local: _ep('127.0.0.1', 5060),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(transport.sent, hasLength(2));
      final resp = _parser
              .parse(Uint8List.fromList(transport.sent[1].bytes))
          as SipResponse;
      expect(resp.statusCode, 401);
      expect(loc.totalBindings, 0);
    });
  });
}
