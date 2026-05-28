import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uas/sip_uas.dart';
import 'package:test/test.dart';

const _parser = SipParser();

final _localEp = Endpoint(
  address: InternetAddress.loopbackIPv4,
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _peerEp = Endpoint(
  address: InternetAddress('192.0.2.10'),
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _localContact =
    NameAddr.parse('<sip:uas@127.0.0.1:5060;transport=udp>');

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
    _incoming.add(InboundSipMessage(
      message: msg,
      source: from ?? _peerEp,
      local: _localEp,
      receivedAt: DateTime.now(),
    ));
  }
}

String _invite({String fromTag = 'alice'}) =>
    'INVITE sip:bob@127.0.0.1:5060 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=z9hG4bK-inv\r\n'
    'Max-Forwards: 70\r\n'
    'From: "Alice" <sip:alice@atlanta.example>;tag=$fromTag\r\n'
    'To: "Bob" <sip:bob@127.0.0.1:5060>\r\n'
    'Call-ID: test-call-1\r\n'
    'CSeq: 1 INVITE\r\n'
    'Contact: <sip:alice@192.0.2.10:5060>\r\n'
    'Content-Length: 0\r\n\r\n';

String _inDialog({
  required String method,
  required int cseq,
  required String fromTag,
  required String toTag,
  String contact = '<sip:alice@192.0.2.10:5060>',
}) =>
    '$method sip:uas@127.0.0.1:5060;transport=udp SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=z9hG4bK-$method\r\n'
    'Max-Forwards: 70\r\n'
    'From: "Alice" <sip:alice@atlanta.example>;tag=$fromTag\r\n'
    'To: "Bob" <sip:bob@127.0.0.1:5060>;tag=$toTag\r\n'
    'Call-ID: test-call-1\r\n'
    'CSeq: $cseq $method\r\n'
    'Contact: $contact\r\n'
    'Content-Length: 0\r\n\r\n';

String _options() =>
    'OPTIONS sip:127.0.0.1:5060 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 192.0.2.10:5060;branch=z9hG4bK-opt\r\n'
    'Max-Forwards: 70\r\n'
    'From: <sip:caller@example.com>;tag=foo\r\n'
    'To: <sip:127.0.0.1:5060>\r\n'
    'Call-ID: opt-1\r\n'
    'CSeq: 1 OPTIONS\r\n'
    'Content-Length: 0\r\n\r\n';

UasRunner _runner(
  _FakeTransport t, {
  required DialogStore store,
  UasInviteHandler? onInvite,
  UasInDialogHandler? onInDialog,
  UasAckHandler? onAck,
  UasNonDialogHandler? onNonDialog,
  String localTag = 'uas-tag',
}) {
  return UasRunner(
    transport: t,
    dialogStore: store,
    localContact: _localContact,
    localTagGenerator: () => localTag,
    onInvite: onInvite,
    onInDialogRequest: onInDialog,
    onAck: onAck,
    onNonDialogRequest: onNonDialog,
  );
}

SipResponse _lastResponse(_FakeTransport t) =>
    _parser.parse(t.sent.last.bytes) as SipResponse;

void main() {
  group('UasRunner – INVITE', () {
    test('handler returning 200 OK creates and confirms a dialog', () async {
      final t = _FakeTransport();
      final store = InMemoryDialogStore();
      Dialog? captured;
      final runner = _runner(
        t,
        store: store,
        onInvite: (inbound, ctx) async {
          captured = ctx.dialog;
          return UasReply.ok(body: utf8.encode('v=0\r\n'), contentType: 'application/sdp');
        },
      );
      await runner.start();
      addTearDown(runner.stop);

      t.receive(_invite());
      await Future<void>.delayed(Duration.zero);

      expect(t.sent, hasLength(1));
      final res = _lastResponse(t);
      expect(res.statusCode, 200);
      expect(res.parseTo().tag, 'uas-tag');
      expect(res.parseFrom().tag, 'alice');
      expect(res.parseContacts().single.uri.toString(),
          'sip:uas@127.0.0.1:5060;transport=udp');
      expect(res.firstHeader('content-type')!.value(), 'application/sdp');

      expect(captured, isNotNull);
      expect(store.length, 1);
      expect(captured!.state, DialogState.confirmed);
    });

    test('handler can emit a provisional before its final reply',
        () async {
      final t = _FakeTransport();
      final runner = _runner(
        t,
        store: InMemoryDialogStore(),
        onInvite: (inbound, ctx) async {
          await ctx.sendProvisional(UasReply.ringing());
          return UasReply.ok();
        },
      );
      await runner.start();
      addTearDown(runner.stop);

      t.receive(_invite());
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(t.sent, hasLength(2));
      final ringing = _parser.parse(t.sent[0].bytes) as SipResponse;
      final ok = _parser.parse(t.sent[1].bytes) as SipResponse;
      expect(ringing.statusCode, 180);
      expect(ringing.parseTo().tag, 'uas-tag');
      expect(ok.statusCode, 200);
    });

    test('100 Trying does not stamp a To-tag', () async {
      final t = _FakeTransport();
      final runner = _runner(
        t,
        store: InMemoryDialogStore(),
        onInvite: (inbound, ctx) async {
          await ctx.sendProvisional(UasReply.trying());
          return UasReply.ok();
        },
      );
      await runner.start();
      addTearDown(runner.stop);
      t.receive(_invite());
      await Future<void>.delayed(const Duration(milliseconds: 10));

      final trying = _parser.parse(t.sent.first.bytes) as SipResponse;
      expect(trying.statusCode, 100);
      expect(trying.parseTo().tag, isNull);
    });

    test('error final response does not store a dialog', () async {
      final t = _FakeTransport();
      final store = InMemoryDialogStore();
      final runner = _runner(
        t,
        store: store,
        onInvite: (inbound, ctx) async => UasReply.busy(),
      );
      await runner.start();
      addTearDown(runner.stop);
      t.receive(_invite());
      await Future<void>.delayed(Duration.zero);

      expect(_lastResponse(t).statusCode, 486);
      expect(store.length, 0);
    });

    test('no handler → 501 Not Implemented', () async {
      final t = _FakeTransport();
      final runner = _runner(t, store: InMemoryDialogStore());
      await runner.start();
      addTearDown(runner.stop);
      t.receive(_invite());
      await Future<void>.delayed(Duration.zero);

      expect(_lastResponse(t).statusCode, 501);
    });

    test('returning a 1xx as the final reply is a programming error',
        () async {
      final t = _FakeTransport();
      final errors = <Object>[];
      final runner = UasRunner(
        transport: t,
        dialogStore: InMemoryDialogStore(),
        localContact: _localContact,
        localTagGenerator: () => 'uas-tag',
        onInvite: (_, __) async => UasReply.ringing(),
        onError: (e, st) => errors.add(e),
      );
      await runner.start();
      addTearDown(runner.stop);
      t.receive(_invite());
      await Future<void>.delayed(Duration.zero);

      expect(errors.single, isA<StateError>());
    });
  });

  group('UasRunner – in-dialog', () {
    Future<({_FakeTransport t, InMemoryDialogStore store, Dialog dialog})>
        confirmed({UasInDialogHandler? onInDialog, UasAckHandler? onAck}) async {
      final t = _FakeTransport();
      final store = InMemoryDialogStore();
      final runner = _runner(
        t,
        store: store,
        onInvite: (inbound, ctx) async => UasReply.ok(),
        onInDialog: onInDialog,
        onAck: onAck,
      );
      await runner.start();
      addTearDown(runner.stop);
      t.receive(_invite());
      await Future<void>.delayed(Duration.zero);
      t.sent.clear();
      return (t: t, store: store, dialog: store.all.single);
    }

    test('BYE → handler → 200 OK terminates the dialog', () async {
      final state = await confirmed(
        onInDialog: (dialog, inbound) async => UasReply.ok(),
      );
      state.t.receive(_inDialog(
        method: 'BYE',
        cseq: 2,
        fromTag: 'alice',
        toTag: 'uas-tag',
      ));
      await Future<void>.delayed(Duration.zero);
      expect(_lastResponse(state.t).statusCode, 200);
      expect(state.store.length, 0);
      expect(state.dialog.state, DialogState.terminated);
    });

    test('ACK on confirmed dialog → onAck, no response sent', () async {
      var acked = false;
      final state = await confirmed(
        onAck: (dialog, inbound) async {
          acked = true;
        },
      );
      state.t.receive(_inDialog(
        method: 'ACK',
        cseq: 1,
        fromTag: 'alice',
        toTag: 'uas-tag',
      ));
      await Future<void>.delayed(Duration.zero);
      expect(acked, isTrue);
      expect(state.t.sent, isEmpty);
    });

    test('re-INVITE refreshes the remote target', () async {
      final state = await confirmed(
        onInDialog: (dialog, inbound) async => UasReply.ok(),
      );
      state.t.receive(_inDialog(
        method: 'INVITE',
        cseq: 2,
        fromTag: 'alice',
        toTag: 'uas-tag',
        contact: '<sip:alice@198.51.100.7:6060>',
      ));
      await Future<void>.delayed(Duration.zero);
      expect(_lastResponse(state.t).statusCode, 200);
      expect(state.dialog.remoteTarget.uri.host, '198.51.100.7');
      expect(state.dialog.remoteTarget.uri.port, 6060);
    });

    test('out-of-order CSeq → 500', () async {
      final state = await confirmed(
        onInDialog: (dialog, inbound) async => UasReply.ok(),
      );
      // The dialog's remoteSeq was seeded from the original INVITE (1).
      state.t.receive(_inDialog(
        method: 'INFO',
        cseq: 1,
        fromTag: 'alice',
        toTag: 'uas-tag',
      ));
      await Future<void>.delayed(Duration.zero);
      expect(_lastResponse(state.t).statusCode, 500);
    });

    test('request with unknown To-tag → 481', () async {
      final state = await confirmed(
        onInDialog: (dialog, inbound) async => UasReply.ok(),
      );
      state.t.receive(_inDialog(
        method: 'BYE',
        cseq: 9,
        fromTag: 'alice',
        toTag: 'someone-else',
      ));
      await Future<void>.delayed(Duration.zero);
      expect(_lastResponse(state.t).statusCode, 481);
    });
  });

  group('UasRunner – non-dialog', () {
    test('OPTIONS dispatched to onNonDialogRequest', () async {
      final t = _FakeTransport();
      InboundSipMessage? seen;
      final runner = _runner(
        t,
        store: InMemoryDialogStore(),
        onNonDialog: (inbound) async {
          seen = inbound;
          return UasReply.ok();
        },
      );
      await runner.start();
      addTearDown(runner.stop);

      t.receive(_options());
      await Future<void>.delayed(Duration.zero);
      expect((seen!.message as SipRequest).method, 'OPTIONS');
      expect(_lastResponse(t).statusCode, 200);
    });

    test('OPTIONS with no handler → 405', () async {
      final t = _FakeTransport();
      final runner = _runner(t, store: InMemoryDialogStore());
      await runner.start();
      addTearDown(runner.stop);
      t.receive(_options());
      await Future<void>.delayed(Duration.zero);
      expect(_lastResponse(t).statusCode, 405);
    });
  });
}
