import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uac/sip_uac.dart';
import 'package:test/test.dart';

const _parser = SipParser();

Endpoint _ep(int port) => Endpoint(
      address: InternetAddress('192.0.2.1'),
      port: port,
      protocol: TransportProtocol.udp,
    );

SipResponse _resp(int status, String reason) {
  final wire = 'SIP/2.0 $status $reason\r\n'
      'Via: SIP/2.0/UDP 127.0.0.1:5060;branch=z9hG4bKfake\r\n'
      'From: <sip:alice@example.com>;tag=a\r\n'
      'To: <sip:bob@example.com>;tag=b\r\n'
      'Call-ID: fake-1\r\n'
      'CSeq: 1 INVITE\r\n'
      'Content-Length: 0\r\n\r\n';
  return _parser.parse(Uint8List.fromList(utf8.encode(wire))) as SipResponse;
}

OutboundRequest _invite() => OutboundRequest(
      method: 'INVITE',
      requestUri: SipUri.parse('sip:bob@example.com'),
      from: NameAddr.parse('<sip:alice@example.com>'),
      to: NameAddr.parse('<sip:bob@example.com>'),
    );

class _FakeCall implements InviteCall {
  _FakeCall();
  final _responses = StreamController<SipResponse>.broadcast();
  final _final = Completer<SipResponse>();
  int cancelCount = 0;

  @override
  Stream<SipResponse> get responses => _responses.stream;
  @override
  Future<SipResponse> get finalResponse => _final.future;
  @override
  Future<void> cancel() async {
    cancelCount++;
  }

  void emit(SipResponse r) => _responses.add(r);
  void complete(SipResponse r) {
    if (!_responses.isClosed) _responses.add(r);
    _final.complete(r);
  }

  void fail(Object e) {
    _final.completeError(e);
  }

  Future<void> dispose() async {
    if (!_final.isCompleted) {
      _final.completeError(StateError('disposed'));
    }
    await _final.future.then<void>((_) {}, onError: (Object _) {});
    await _responses.close();
  }
}

void main() {
  final target = SipUri.parse('sip:bob@example.com');

  group('InviteFailoverSender', () {
    test('commits on the first non-503 final response', () async {
      final ep1 = _ep(5061);
      final ep2 = _ep(5062);
      _FakeCall? last;
      final sender = InviteFailoverSender(
        resolveTargets: (_) async => [ep1, ep2],
        sendOp: (req, ep) async {
          final c = _FakeCall();
          Timer.run(() => c.complete(_resp(200, 'OK')));
          last = c;
          return c;
        },
      );

      final call = await sender.send(_invite(), target);
      final rsp = await call.finalResponse;
      expect(rsp.statusCode, 200);
      expect(sender.lastAttempted, [ep1]);
      expect(last!.cancelCount, 0);
    });

    test('commits on the first provisional response', () async {
      final ep1 = _ep(5061);
      final ep2 = _ep(5062);
      late _FakeCall created;
      final sender = InviteFailoverSender(
        resolveTargets: (_) async => [ep1, ep2],
        sendOp: (req, ep) async {
          final c = _FakeCall();
          created = c;
          Timer.run(() => c.emit(_resp(180, 'Ringing')));
          return c;
        },
      );

      final call = await sender.send(_invite(), target);
      expect(sender.lastAttempted, [ep1]);
      expect(identical(call, created), isTrue);
      await created.dispose();
    });

    test('fails over on 503 final, then commits', () async {
      final ep1 = _ep(5061);
      final ep2 = _ep(5062);
      final ep3 = _ep(5063);
      final calls = <_FakeCall>[];
      final sender = InviteFailoverSender(
        resolveTargets: (_) async => [ep1, ep2, ep3],
        sendOp: (req, ep) async {
          final c = _FakeCall();
          calls.add(c);
          Timer.run(() {
            if (ep == ep1 || ep == ep2) {
              c.complete(_resp(503, 'Service Unavailable'));
            } else {
              c.complete(_resp(200, 'OK'));
            }
          });
          return c;
        },
      );

      final call = await sender.send(_invite(), target);
      final rsp = await call.finalResponse;
      expect(rsp.statusCode, 200);
      expect(sender.lastAttempted, [ep1, ep2, ep3]);
      // cancel() called on the two failed-over calls.
      expect(calls[0].cancelCount, 1);
      expect(calls[1].cancelCount, 1);
      expect(calls[2].cancelCount, 0);
    });

    test('fails over on sendOp throw', () async {
      final ep1 = _ep(5061);
      final ep2 = _ep(5062);
      final sender = InviteFailoverSender(
        resolveTargets: (_) async => [ep1, ep2],
        sendOp: (req, ep) async {
          if (ep == ep1) throw StateError('transport down');
          final c = _FakeCall();
          Timer.run(() => c.complete(_resp(200, 'OK')));
          return c;
        },
      );

      final call = await sender.send(_invite(), target);
      final rsp = await call.finalResponse;
      expect(rsp.statusCode, 200);
      expect(sender.lastAttempted, [ep1, ep2]);
    });

    test('throws FailoverExhausted when every endpoint fails', () async {
      final ep1 = _ep(5061);
      final ep2 = _ep(5062);
      final sender = InviteFailoverSender(
        resolveTargets: (_) async => [ep1, ep2],
        sendOp: (req, ep) async {
          final c = _FakeCall();
          Timer.run(() => c.complete(_resp(503, 'Service Unavailable')));
          return c;
        },
      );

      await expectLater(
        sender.send(_invite(), target),
        throwsA(isA<FailoverExhausted>()
            .having((e) => e.attempted.length, 'attempts', 2)),
      );
    });

    test('throws FailoverNoTargets on empty resolve', () async {
      final sender = InviteFailoverSender(
        resolveTargets: (_) async => const <Endpoint>[],
        sendOp: (req, ep) async => _FakeCall(),
      );
      await expectLater(
        sender.send(_invite(), target),
        throwsA(isA<FailoverNoTargets>()),
      );
    });
  });
}
