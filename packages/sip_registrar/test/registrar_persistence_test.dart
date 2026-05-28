// End-to-end persistence integration test: a Registrar wired to
// JsonFileLocationService accepts a REGISTER, the on-disk JSON store
// contains the binding, the runner shuts down, and a fresh
// JsonFileLocationService.open() on the same file recovers the
// binding without further REGISTERs.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
  group('Registrar persistence', () {
    late Directory tmp;
    late File store;
    final localEp = _ep('127.0.0.1', 5060);
    final uacEp = _ep('127.0.0.1', 6001);

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('registrar-persist-');
      store = File('${tmp.path}/bindings.json');
    });

    tearDown(() async {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test(
      'REGISTER persists; binding survives runner restart',
      () async {
        // ---- First boot: empty store ----
        final location1 = await JsonFileLocationService.open(store);
        expect(location1.totalBindings, 0);
        final registrar1 = Registrar(
          locationService: location1,
          servedDomains: const {'sip.example.com'},
        );
        final transport1 = _FakeTransport(local: localEp);
        final runner1 = RegistrarRunner(
          transport: transport1,
          registrar: registrar1,
        );
        await runner1.start();

        transport1.deliver(
          _inbound(
            _registerWire(callId: 'persist-1', cseq: 1),
            source: uacEp,
            local: localEp,
          ),
        );
        // Persist involves real file I/O — pump until the runner has
        // produced the 200 OK (which only happens after upsert resolved).
        final deadline =
            DateTime.now().add(const Duration(seconds: 2));
        while (transport1.sent.isEmpty &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        expect(transport1.sent, hasLength(1));
        final resp = _parser
                .parse(Uint8List.fromList(transport1.sent.single.bytes))
            as SipResponse;
        expect(resp.statusCode, 200);
        expect(location1.totalBindings, 1);
        expect(store.existsSync(), isTrue,
            reason: 'upsert must have persisted to disk');

        await runner1.stop();
        await transport1.close();

        // ---- Second boot: same file ----
        final location2 = await JsonFileLocationService.open(store);
        expect(location2.totalBindings, 1,
            reason: 'binding must be recovered from disk');
        final bindings = await location2.get(
          canonicalAor(SipUri.parse('sip:alice@sip.example.com')),
        );
        expect(bindings, hasLength(1));
        expect(
          bindings.single.contact.uri.toString(),
          'sip:alice@10.0.0.1:5060',
        );
      },
    );
  });
}
