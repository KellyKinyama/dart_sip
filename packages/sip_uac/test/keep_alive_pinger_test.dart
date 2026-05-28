import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uac/sip_uac.dart';
import 'package:test/test.dart';

import '../../sip_transaction/test/fake_scheduler.dart';

const _parser = SipParser();

final _localEp = Endpoint(
  address: InternetAddress.loopbackIPv4,
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _peerEp = Endpoint(
  address: InternetAddress('192.0.2.40'),
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _localContact = NameAddr.parse('<sip:uac@127.0.0.1:5060;transport=udp>');

class _FakeTransport implements SipTransport {
  final _incoming = StreamController<InboundSipMessage>.broadcast();
  final _events = StreamController<TransportEvent>.broadcast();
  final List<({Uint8List bytes, Endpoint dest})> sent = [];

  @override
  Endpoint get localEndpoint => _localEp;

  @override
  Stream<InboundSipMessage> get incoming => _incoming.stream;

  @override
  Stream<TransportEvent> get events => _events.stream;

  @override
  Future<void> start() async {}

  @override
  Future<void> close() async {
    await _incoming.close();
    await _events.close();
  }

  @override
  Future<void> send(List<int> bytes, Endpoint destination) async {
    sent.add((bytes: Uint8List.fromList(bytes), dest: destination));
  }

  void receive(String wire, {Endpoint? from}) {
    final msg = _parser.parse(Uint8List.fromList(utf8.encode(wire)));
    _incoming.add(
      InboundSipMessage(
        message: msg,
        source: from ?? _peerEp,
        local: _localEp,
        receivedAt: DateTime.now(),
      ),
    );
  }
}

String _ok200ForOptions(Uint8List requestBytes) {
  final req = _parser.parse(requestBytes) as SipRequest;
  final via = req.firstHeader('via')!.value();
  final from = req.firstHeader('from')!.value();
  final to = req.firstHeader('to')!.value();
  final callId = req.callId!;
  final cseq = req.firstHeader('cseq')!.value();
  return 'SIP/2.0 200 OK\r\n'
      'Via: $via\r\n'
      'From: $from\r\n'
      'To: $to;tag=peer\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: $cseq\r\n'
      'Content-Length: 0\r\n\r\n';
}

Future<void> _pump([int n = 4]) async {
  for (var i = 0; i < n; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  group('KeepAlivePinger', () {
    late _FakeTransport transport;
    late FakeScheduler scheduler;
    late TransactionalUacRunner runner;
    late StreamController<void> ticks;
    late KeepAlivePinger pinger;

    setUp(() {
      transport = _FakeTransport();
      scheduler = FakeScheduler();
      runner = TransactionalUacRunner(
        transport: transport,
        localContact: _localContact,
        scheduler: scheduler,
      );
      runner.start();
      ticks = StreamController<void>.broadcast();
      pinger = KeepAlivePinger(
        runner: runner,
        targetUri: SipUri.parse('sip:peer@192.0.2.40:5060'),
        destination: _peerEp,
        from: NameAddr.parse('<sip:probe@127.0.0.1>'),
        tickSource: ticks.stream,
      );
    });

    tearDown(() async {
      await pinger.stop();
      await ticks.close();
      await transport.close();
    });

    test('emits KeepAliveAlive when probe receives a final response', () async {
      final events = <KeepAliveEvent>[];
      pinger.events.listen(events.add);
      pinger.start();

      ticks.add(null);
      await _pump();
      expect(transport.sent, hasLength(1));
      final probe = _parser.parse(transport.sent.single.bytes) as SipRequest;
      expect(probe.method, 'OPTIONS');

      transport.receive(_ok200ForOptions(transport.sent.single.bytes));
      await _pump();

      expect(events.whereType<KeepAliveAlive>(), hasLength(1));
      expect(pinger.consecutiveFailures, 0);
    });

    test(
      'emits KeepAliveFailed with incrementing counter on Timer F',
      () async {
        final events = <KeepAliveEvent>[];
        pinger.events.listen(events.add);
        pinger.start();

        // Probe 1 — never answered.
        ticks.add(null);
        await _pump();
        expect(transport.sent, hasLength(1));
        // Drain Timer E retransmissions + Timer F (~32s for non-INVITE).
        scheduler.advance(const Duration(seconds: 64));
        await _pump();
        expect(events.whereType<KeepAliveFailed>(), hasLength(1));
        expect(events.whereType<KeepAliveFailed>().last.consecutiveFailures, 1);
        expect(pinger.consecutiveFailures, 1);

        // Probe 2 — also never answered.
        ticks.add(null);
        await _pump();
        scheduler.advance(const Duration(seconds: 64));
        await _pump();
        expect(events.whereType<KeepAliveFailed>(), hasLength(2));
        expect(events.whereType<KeepAliveFailed>().last.consecutiveFailures, 2);
      },
    );

    test('successful probe resets consecutiveFailures', () async {
      final events = <KeepAliveEvent>[];
      pinger.events.listen(events.add);
      pinger.start();

      // Probe 1 — times out.
      ticks.add(null);
      await _pump();
      scheduler.advance(const Duration(seconds: 64));
      await _pump();
      expect(pinger.consecutiveFailures, 1);

      // Probe 2 — answered 200.
      final sentBefore = transport.sent.length;
      ticks.add(null);
      await _pump();
      expect(transport.sent.length, greaterThan(sentBefore));
      transport.receive(_ok200ForOptions(transport.sent.last.bytes));
      await _pump();

      expect(events.whereType<KeepAliveAlive>(), hasLength(1));
      expect(pinger.consecutiveFailures, 0);
    });
  });
}
