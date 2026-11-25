@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

void main() {
  group('UdpSipTransport', () {
    late UdpSipTransport server;
    late UdpSipTransport client;

    setUp(() async {
      server = UdpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0, // ephemeral
      );
      client = UdpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      await server.start();
      await client.start();
    });

    tearDown(() async {
      await client.close();
      await server.close();
    });

    test('delivers every datagram of a back-to-back send burst', () async {
      const count = 20;
      final got = <String>[];
      final all = Completer<void>();
      server.incoming.listen((msg) {
        got.add(msg.message.callId!);
        if (got.length == count && !all.isCompleted) all.complete();
      });

      // Fire the sends without awaiting each one, like a UAS answering a
      // CANCEL (200) and the INVITE (487) in the same tick.
      final sends = [
        for (var i = 0; i < count; i++)
          client.send(
            utf8.encode(
              _buildOptions(
                toHost: '127.0.0.1',
                toPort: server.localEndpoint.port,
                fromPort: client.localEndpoint.port,
              ).replaceFirst(RegExp(r'Call-ID: [^\r]*'), 'Call-ID: burst-$i'),
            ),
            server.localEndpoint,
          ),
      ];
      await Future.wait(sends);

      await all.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => fail('received ${got.length} of $count'),
      );
      expect(got, [for (var i = 0; i < count; i++) 'burst-$i']);
    });

    test('round-trips an OPTIONS request and a 200 response', () async {
      final received = Completer<InboundSipMessage>();
      final responded = Completer<InboundSipMessage>();

      server.incoming.listen((msg) async {
        received.complete(msg);
        final req = msg.message as SipRequest;
        final via = req.parseVias().first;
        final response = _buildOk(
          via: via,
          from: req.firstHeader('from')!.value(),
          to: req.firstHeader('to')!.value(),
          callId: req.callId!,
          cseq: req.parseCSeq(),
        );
        await server.send(utf8.encode(response), msg.source);
      });

      client.incoming.listen(responded.complete);

      final options = _buildOptions(
        toHost: '127.0.0.1',
        toPort: server.localEndpoint.port,
        fromPort: client.localEndpoint.port,
      );
      await client.send(utf8.encode(options), server.localEndpoint);

      final got = await received.future.timeout(const Duration(seconds: 2));
      expect(got.message, isA<SipRequest>());
      expect((got.message as SipRequest).method, 'OPTIONS');
      expect(got.source.address.address, '127.0.0.1');
      expect(got.source.port, client.localEndpoint.port);

      final reply = await responded.future.timeout(const Duration(seconds: 2));
      expect(reply.message, isA<SipResponse>());
      expect((reply.message as SipResponse).statusCode, 200);
    });

    test('surfaces a parse error event without breaking the stream', () async {
      final errs = <TransportEvent>[];
      final sub = server.events.listen(errs.add);

      // Garbage that's long enough to pass the soft floor but unparseable.
      const junk = 'this is not a SIP message at all, no CRLFs nada really';
      await client.send(utf8.encode(junk), server.localEndpoint);

      // Then a real OPTIONS that must still arrive.
      final got = Completer<InboundSipMessage>();
      server.incoming.listen(got.complete);
      await client.send(
        utf8.encode(
          _buildOptions(
            toHost: '127.0.0.1',
            toPort: server.localEndpoint.port,
            fromPort: client.localEndpoint.port,
          ),
        ),
        server.localEndpoint,
      );

      final ok = await got.future.timeout(const Duration(seconds: 2));
      expect((ok.message as SipRequest).method, 'OPTIONS');
      // Give the error event a tick to flush.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(errs.whereType<TransportParseError>(), isNotEmpty);
      await sub.cancel();
    });

    test('drops CRLFCRLF keep-alive without surfacing an error', () async {
      final errs = <TransportEvent>[];
      final sub = server.events.listen(errs.add);
      await client.send(<int>[0x0D, 0x0A, 0x0D, 0x0A], server.localEndpoint);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(errs, isEmpty);
      await sub.cancel();
    });
  });
}

String _buildOptions({
  required String toHost,
  required int toPort,
  required int fromPort,
}) =>
    'OPTIONS sip:server@$toHost:$toPort SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:$fromPort;branch=z9hG4bK-test-${_branch()}'
    ';rport\r\n'
    'Max-Forwards: 70\r\n'
    'To: <sip:server@$toHost:$toPort>\r\n'
    'From: <sip:client@127.0.0.1:$fromPort>;tag=${_tag()}\r\n'
    'Call-ID: ${_callId()}@127.0.0.1\r\n'
    'CSeq: 1 OPTIONS\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

String _buildOk({
  required ViaHeader via,
  required String from,
  required String to,
  required String callId,
  required CSeqHeader cseq,
}) =>
    'SIP/2.0 200 OK\r\n'
    'Via: ${via.toString()}\r\n'
    'From: $from\r\n'
    'To: $to\r\n'
    'Call-ID: $callId\r\n'
    'CSeq: ${cseq.toString()}\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

int _seq = 0;
String _branch() => '${DateTime.now().microsecondsSinceEpoch}-${_seq++}';
String _tag() => '${DateTime.now().microsecondsSinceEpoch ^ _seq++}';
String _callId() => 'call-${DateTime.now().microsecondsSinceEpoch}-${_seq++}';
