import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

void main() {
  group('RegistrarRunner', () {
    late _FakeTransport transport;
    late InMemoryLocationService loc;
    late Registrar registrar;
    late RegistrarRunner runner;
    const parser = SipParser();

    final localEp = _ep('127.0.0.1', 5060);
    final uacEp = _ep('127.0.0.1', 6001);

    setUp(() async {
      transport = _FakeTransport(local: localEp);
      loc = InMemoryLocationService();
      registrar = Registrar(
        locationService: loc,
        servedDomains: const {'sip.example.com'},
      );
      runner = RegistrarRunner(transport: transport, registrar: registrar);
      await runner.start();
    });

    tearDown(() async {
      await runner.stop();
      await transport.close();
    });

    test('REGISTER → 200 OK is written back to source endpoint', () async {
      transport.deliver(
        _inbound(
          _registerWire(callId: 'rr-1', cseq: 1),
          source: uacEp,
          local: localEp,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(transport.sent, hasLength(1));
      expect(transport.sent.single.destination, uacEp);
      final resp =
          parser.parse(Uint8List.fromList(transport.sent.single.bytes))
              as SipResponse;
      expect(resp.statusCode, 200);
      expect(loc.totalBindings, 1);
      final binding = (await loc.get('sip:alice@sip.example.com')).single;
      expect(binding.source, uacEp, reason: 'the REGISTER flow is kept');
    });

    test(
      'non-REGISTER without onNonRegister gets 405 from registrar',
      () async {
        transport.deliver(
          _inbound(
            _inviteWire(callId: 'inv-1'),
            source: uacEp,
            local: localEp,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        final resp =
            parser.parse(Uint8List.fromList(transport.sent.single.bytes))
                as SipResponse;
        expect(resp.statusCode, 405);
      },
    );

    test('responses inbound are ignored', () async {
      const wire =
          'SIP/2.0 200 OK\r\n'
          'Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-x\r\n'
          'To: <sip:alice@sip.example.com>;tag=t\r\n'
          'From: <sip:alice@sip.example.com>;tag=a\r\n'
          'Call-ID: x\r\n'
          'CSeq: 1 REGISTER\r\n'
          'Content-Length: 0\r\n'
          '\r\n';
      transport.deliver(_inbound(wire, source: uacEp, local: localEp));
      await Future<void>.delayed(Duration.zero);
      expect(transport.sent, isEmpty);
    });

    test('onNonRegister hook receives non-REGISTER requests', () async {
      await runner.stop();
      InboundSipMessage? captured;
      runner = RegistrarRunner(
        transport: transport,
        registrar: registrar,
        onNonRegister: (m) async => captured = m,
      );
      await runner.start();
      transport.deliver(
        _inbound(
          _inviteWire(callId: 'inv-2'),
          source: uacEp,
          local: localEp,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(transport.sent, isEmpty);
      expect(captured, isNotNull);
      expect((captured!.message as SipRequest).method, 'INVITE');
    });

    test('handler errors are surfaced via onError', () async {
      await runner.stop();
      Object? captured;
      transport = _FakeTransport(local: localEp, failSend: true);
      runner = RegistrarRunner(
        transport: transport,
        registrar: registrar,
        onError: (e, _) => captured = e,
      );
      await runner.start();
      transport.deliver(
        _inbound(
          _registerWire(callId: 'rr-err', cseq: 1),
          source: uacEp,
          local: localEp,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(captured, isA<StateError>());
    });
  });
}

// ---------------- helpers ----------------

Endpoint _ep(String host, int port) => Endpoint(
  address: InternetAddress(host),
  port: port,
  protocol: TransportProtocol.udp,
);

InboundSipMessage _inbound(
  String wire, {
  required Endpoint source,
  required Endpoint local,
}) {
  final parsed = const SipParser().parse(Uint8List.fromList(utf8.encode(wire)));
  return InboundSipMessage(
    message: parsed,
    source: source,
    local: local,
    receivedAt: DateTime.now(),
  );
}

String _registerWire({required String callId, required int cseq}) =>
    'REGISTER sip:sip.example.com SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-$callId\r\n'
    'Max-Forwards: 70\r\n'
    'To: <sip:alice@sip.example.com>\r\n'
    'From: <sip:alice@sip.example.com>;tag=a\r\n'
    'Call-ID: $callId\r\n'
    'CSeq: $cseq REGISTER\r\n'
    'Contact: <sip:alice@10.0.0.1:5060>\r\n'
    'Expires: 600\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

String _inviteWire({required String callId}) =>
    'INVITE sip:bob@sip.example.com SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-$callId\r\n'
    'Max-Forwards: 70\r\n'
    'To: <sip:bob@sip.example.com>\r\n'
    'From: <sip:alice@sip.example.com>;tag=a\r\n'
    'Call-ID: $callId\r\n'
    'CSeq: 1 INVITE\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

class _SentDatagram {
  _SentDatagram(this.bytes, this.destination);
  final List<int> bytes;
  final Endpoint destination;
}

class _FakeTransport implements SipTransport {
  _FakeTransport({required Endpoint local, this.failSend = false})
    : _local = local;

  final Endpoint _local;
  final bool failSend;

  final StreamController<InboundSipMessage> _incoming =
      StreamController<InboundSipMessage>.broadcast();
  final StreamController<TransportEvent> _events =
      StreamController<TransportEvent>.broadcast();
  final List<_SentDatagram> sent = <_SentDatagram>[];
  var _started = false;

  void deliver(InboundSipMessage msg) => _incoming.add(msg);

  @override
  Endpoint get localEndpoint => _local;

  @override
  Stream<InboundSipMessage> get incoming => _incoming.stream;

  @override
  Stream<TransportEvent> get events => _events.stream;

  @override
  Future<void> start() async {
    if (_started) throw StateError('already started');
    _started = true;
  }

  @override
  Future<void> close() async {
    if (!_incoming.isClosed) await _incoming.close();
    if (!_events.isClosed) await _events.close();
  }

  @override
  Future<void> send(List<int> bytes, Endpoint destination) async {
    if (failSend) throw StateError('boom');
    sent.add(_SentDatagram(bytes, destination));
  }
}
