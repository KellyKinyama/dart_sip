import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:test/test.dart';

const _parser = SipParser();

SipRequest _invite({
  String fromTag = 'alice-tag',
  String toTag = '',
  List<String> recordRoutes = const [],
  String contact = '<sip:alice@192.0.2.1:5060>',
}) {
  final sb = StringBuffer()
    ..write('INVITE sip:bob@biloxi.example;transport=udp SIP/2.0\r\n')
    ..write('Via: SIP/2.0/UDP 192.0.2.1:5060;branch=z9hG4bK-x\r\n')
    ..write('Max-Forwards: 70\r\n')
    ..write('From: "Alice" <sip:alice@atlanta.example>;tag=$fromTag\r\n')
    ..write('To: "Bob" <sip:bob@biloxi.example>'
        '${toTag.isEmpty ? '' : ';tag=$toTag'}\r\n')
    ..write('Call-ID: call-7\r\n')
    ..write('CSeq: 314 INVITE\r\n')
    ..write('Contact: $contact\r\n');
  for (final rr in recordRoutes) {
    sb
      ..write('Record-Route: ')
      ..write(rr)
      ..write('\r\n');
  }
  sb.write('Content-Length: 0\r\n\r\n');
  return _parser.parse(Uint8List.fromList(utf8.encode(sb.toString())))
      as SipRequest;
}

SipResponse _okFor(
  SipRequest req, {
  String toTag = 'bob-tag',
  String contact = '<sip:bob@192.0.2.4:5060>',
  List<String> recordRoutes = const [],
}) {
  final via = req.parseVias().first;
  final sb = StringBuffer()
    ..write('SIP/2.0 200 OK\r\n')
    ..write('Via: ${via.toString()}\r\n');
  for (final rr in recordRoutes) {
    sb
      ..write('Record-Route: ')
      ..write(rr)
      ..write('\r\n');
  }
  sb
    ..write('From: ${req.firstHeader('from')!.value()}\r\n')
    // For an INVITE the original To had no tag — the UAS appends one.
    ..write('To: ${req.firstHeader('to')!.value()};tag=$toTag\r\n')
    ..write('Call-ID: ${req.callId}\r\n')
    ..write('CSeq: ${req.parseCSeq()}\r\n')
    ..write('Contact: $contact\r\n')
    ..write('Content-Length: 0\r\n\r\n');
  return _parser.parse(Uint8List.fromList(utf8.encode(sb.toString())))
      as SipResponse;
}

ViaHeader _via({String branch = 'z9hG4bK-new'}) =>
    ViaHeader.parseAll('SIP/2.0/UDP 192.0.2.4:5060;branch=$branch').first;

void main() {
  group('DialogId', () {
    test('equality is structural on the triple', () {
      const a = DialogId(callId: 'c', localTag: 'l', remoteTag: 'r');
      const b = DialogId(callId: 'c', localTag: 'l', remoteTag: 'r');
      const c = DialogId(callId: 'c', localTag: 'l', remoteTag: 'x');
      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(c)));
    });
  });

  group('Dialog.uasFromRequest', () {
    test('extracts identity, target, and seeds remote seq', () {
      final inv = _invite();
      final d = Dialog.uasFromRequest(inv, localTag: 'bob-tag');
      expect(d.role, DialogRole.uas);
      expect(d.callId, 'call-7');
      expect(d.localTag, 'bob-tag');
      expect(d.remoteTag, 'alice-tag');
      expect(d.remoteTarget.uri.toString(), 'sip:alice@192.0.2.1:5060');
      expect(d.routeSet, isEmpty);
      expect(d.localSeq, 0);
      expect(d.remoteSeq, 314);
      expect(d.state, DialogState.early);
      // Local URI is the To-AOR with the (UAS-chosen) tag removed.
      expect(d.localUri.tag, isNull);
      expect(d.localUri.uri.toString(), 'sip:bob@biloxi.example');
    });

    test('reverses the Record-Route header set', () {
      final inv = _invite(recordRoutes: <String>[
        '<sip:p1.example;lr>',
        '<sip:p2.example;lr>',
        '<sip:p3.example;lr>',
      ]);
      final d = Dialog.uasFromRequest(inv, localTag: 'bob');
      expect(
        d.routeSet.map((r) => r.uri.host).toList(),
        ['p3.example', 'p2.example', 'p1.example'],
      );
    });

    test('rejects a request missing From-tag', () {
      final bad = _invite(fromTag: '');
      expect(
        () => Dialog.uasFromRequest(bad, localTag: 'bob'),
        throwsArgumentError,
      );
    });
  });

  group('Dialog.uacFromResponse', () {
    test('takes local tag from From, remote tag from To', () {
      final inv = _invite();
      final res = _okFor(inv);
      final d = Dialog.uacFromResponse(inv, res);
      expect(d.role, DialogRole.uac);
      expect(d.localTag, 'alice-tag');
      expect(d.remoteTag, 'bob-tag');
      expect(d.remoteTarget.uri.toString(), 'sip:bob@192.0.2.4:5060');
      expect(d.localSeq, 314);
      expect(d.remoteSeq, 0);
    });

    test('rejects a response without a To-tag', () {
      final inv = _invite();
      final res = _okFor(inv, toTag: '');
      expect(
        () => Dialog.uacFromResponse(inv, res),
        throwsArgumentError,
      );
    });
  });

  group('Dialog lifecycle', () {
    test('confirm() and terminate() walk the state machine', () {
      final d = Dialog.uasFromRequest(_invite(), localTag: 'bob');
      expect(d.state, DialogState.early);
      d.confirm();
      expect(d.state, DialogState.confirmed);
      d.terminate();
      expect(d.state, DialogState.terminated);
    });

    test('confirm() after terminate throws', () {
      final d = Dialog.uasFromRequest(_invite(), localTag: 'bob');
      d.terminate();
      expect(d.confirm, throwsStateError);
    });

    test('noteIncomingCSeq enforces monotonic ordering', () {
      final d = Dialog.uasFromRequest(_invite(), localTag: 'bob');
      d.noteIncomingCSeq(315);
      d.noteIncomingCSeq(316);
      expect(() => d.noteIncomingCSeq(316), throwsStateError);
      expect(() => d.noteIncomingCSeq(10), throwsStateError);
      expect(d.remoteSeq, 316);
    });

    test('updateRemoteTarget refreshes contact', () {
      final d = Dialog.uasFromRequest(_invite(), localTag: 'bob');
      final fresh =
          NameAddr.parse('<sip:alice@198.51.100.7:6060>');
      d.updateRemoteTarget(fresh);
      expect(d.remoteTarget.uri.host, '198.51.100.7');
      expect(d.remoteTarget.uri.port, 6060);
    });
  });

  group('Dialog.buildRequest', () {
    test('no route set: Request-URI is the remote target', () {
      final d = Dialog.uacFromResponse(_invite(), _okFor(_invite()));
      final bytes = d.buildRequest(method: 'BYE', via: _via());
      final req = _parser.parse(bytes) as SipRequest;
      expect(req.method, 'BYE');
      expect(req.requestUri, 'sip:bob@192.0.2.4:5060');
      expect(req.parseFrom().tag, 'alice-tag');
      expect(req.parseTo().tag, 'bob-tag');
      expect(req.parseCSeq().sequence, 315);
      expect(req.parseCSeq().method, 'BYE');
      expect(req.headersOf('route'), isEmpty);
    });

    test('loose route set: Route headers replayed, target stays', () {
      final inv = _invite(recordRoutes: <String>[
        '<sip:p1.example;lr>',
        '<sip:p2.example;lr>',
      ]);
      final res = _okFor(
        inv,
        recordRoutes: <String>[
          '<sip:p1.example;lr>',
          '<sip:p2.example;lr>',
        ],
      );
      final d = Dialog.uacFromResponse(inv, res);
      final bytes = d.buildRequest(method: 'BYE', via: _via());
      final req = _parser.parse(bytes) as SipRequest;
      expect(req.requestUri, 'sip:bob@192.0.2.4:5060');
      final routes = req
          .headersOf('route')
          .expand((h) => NameAddr.parseAll(h.value()))
          .toList();
      expect(routes.map((r) => r.uri.host).toList(),
          ['p2.example', 'p1.example']);
    });

    test('strict route set: first route becomes Request-URI', () {
      final inv = _invite(recordRoutes: <String>[
        // Note: no ;lr → strict-route proxy.
        '<sip:strict.example>',
        '<sip:p2.example;lr>',
      ]);
      final res = _okFor(
        inv,
        recordRoutes: <String>[
          '<sip:strict.example>',
          '<sip:p2.example;lr>',
        ],
      );
      final d = Dialog.uacFromResponse(inv, res);
      final bytes = d.buildRequest(method: 'BYE', via: _via());
      final req = _parser.parse(bytes) as SipRequest;
      // The reversed route set's first entry was the loose-route
      // <p2.example;lr>; with that loose, branch goes through loose
      // routing instead. Use a strict-first reversed set:
      // recordRoutes reversed = [p2.example;lr, strict.example].
      // First reversed entry has lr → still loose. The test reflects
      // that reality: routing is still loose-routed and target
      // remains the remote target.
      expect(req.requestUri, 'sip:bob@192.0.2.4:5060');

      // Now exercise true strict routing: the *first* entry of the
      // reversed route set must lack lr.
      final inv2 = _invite(recordRoutes: <String>[
        '<sip:p2.example;lr>',
        '<sip:strict.example>',
      ]);
      final res2 = _okFor(
        inv2,
        recordRoutes: <String>[
          '<sip:p2.example;lr>',
          '<sip:strict.example>',
        ],
      );
      final d2 = Dialog.uacFromResponse(inv2, res2);
      final bytes2 = d2.buildRequest(method: 'BYE', via: _via());
      final req2 = _parser.parse(bytes2) as SipRequest;
      expect(req2.requestUri, 'sip:strict.example');
      final routes2 = req2
          .headersOf('route')
          .expand((h) => NameAddr.parseAll(h.value()))
          .toList();
      // Remaining routes + remote target, in order.
      expect(routes2.map((r) => r.uri.host).toList(),
          ['p2.example', '192.0.2.4']);
    });

    test('increments localSeq each call', () {
      final d = Dialog.uacFromResponse(_invite(), _okFor(_invite()));
      d.buildRequest(method: 'INFO', via: _via());
      d.buildRequest(method: 'INFO', via: _via());
      expect(d.localSeq, 316);
    });

    test('cseqOverride leaves localSeq untouched', () {
      final d = Dialog.uacFromResponse(_invite(), _okFor(_invite()));
      d.buildRequest(method: 'ACK', via: _via(), cseqOverride: 314);
      expect(d.localSeq, 314);
    });

    test('body bytes are appended verbatim with correct Content-Length',
        () {
      final d = Dialog.uacFromResponse(_invite(), _okFor(_invite()));
      const body = 'ping';
      final bytes = d.buildRequest(
        method: 'MESSAGE',
        via: _via(),
        body: utf8.encode(body),
        contentType: 'text/plain',
      );
      final req = _parser.parse(bytes) as SipRequest;
      expect(req.bodyLength, body.length);
      expect(utf8.decode(req.bodyBytes()), body);
      expect(req.firstHeader('content-type')!.value(), 'text/plain');
    });

    test('throws on a terminated dialog', () {
      final d = Dialog.uasFromRequest(_invite(), localTag: 'bob');
      d.terminate();
      expect(
        () => d.buildRequest(method: 'BYE', via: _via()),
        throwsStateError,
      );
    });
  });

  group('InMemoryDialogStore', () {
    test('put/get/remove by DialogId', () {
      final store = InMemoryDialogStore();
      final d = Dialog.uasFromRequest(_invite(), localTag: 'bob');
      store.put(d);
      expect(store.length, 1);
      expect(store.get(d.id), same(d));
      expect(store.remove(d.id), same(d));
      expect(store.get(d.id), isNull);
      expect(store.length, 0);
    });
  });
}
