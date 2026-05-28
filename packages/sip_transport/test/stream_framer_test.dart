import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

void main() {
  Uint8List wire(String s) => Uint8List.fromList(utf8.encode(s));

  String msg({String body = '', Map<String, String> extra = const {}}) {
    final h = StringBuffer()
      ..write('OPTIONS sip:server SIP/2.0\r\n')
      ..write('Via: SIP/2.0/TCP 127.0.0.1:5060;branch=z9hG4bK-x\r\n')
      ..write('Max-Forwards: 70\r\n')
      ..write('To: <sip:server>\r\n')
      ..write('From: <sip:client>;tag=a\r\n')
      ..write('Call-ID: id\r\n')
      ..write('CSeq: 1 OPTIONS\r\n');
    for (final e in extra.entries) {
      h.write('${e.key}: ${e.value}\r\n');
    }
    h.write('Content-Length: ${body.length}\r\n\r\n');
    h.write(body);
    return h.toString();
  }

  group('SipStreamFramer', () {
    test('emits a single zero-body message from one chunk', () {
      final f = SipStreamFramer();
      final out = f.add(wire(msg())).toList();
      expect(out, hasLength(1));
      expect(utf8.decode(out.single), msg());
      expect(f.pendingBytes, 0);
    });

    test('reassembles a message split across many small chunks', () {
      final f = SipStreamFramer();
      final whole = wire(msg(body: 'hello'));
      final received = <Uint8List>[];
      for (var i = 0; i < whole.length; i++) {
        received.addAll(f.add(Uint8List.sublistView(whole, i, i + 1)));
      }
      expect(received, hasLength(1));
      expect(received.single, whole);
    });

    test('emits multiple back-to-back messages from one chunk', () {
      final f = SipStreamFramer();
      final concatenated = wire('${msg()}${msg(body: 'xyz')}');
      final out = f.add(concatenated).toList();
      expect(out, hasLength(2));
      expect(utf8.decode(out.first), msg());
      expect(utf8.decode(out[1]), msg(body: 'xyz'));
    });

    test('skips leading CRLF/CRLFCRLF keep-alive bytes', () {
      final f = SipStreamFramer();
      final out = f
          .add(wire('\r\n\r\n\r\n${msg()}'))
          .toList();
      expect(out, hasLength(1));
      expect(utf8.decode(out.single), msg());
    });

    test('uses the compact form "l:" for Content-Length', () {
      final f = SipStreamFramer();
      const wireStr =
          'OPTIONS sip:s SIP/2.0\r\n'
          'Via: SIP/2.0/TCP 127.0.0.1:5060;branch=z9hG4bK-x\r\n'
          'CSeq: 1 OPTIONS\r\n'
          'l: 3\r\n'
          '\r\n'
          'BOD';
      final out = f.add(wire(wireStr)).toList();
      expect(out, hasLength(1));
      expect(utf8.decode(out.single), wireStr);
    });

    test('blocks until full body has arrived', () {
      final f = SipStreamFramer();
      // Headers + 4 of 5 body bytes — must not emit yet.
      final w = wire(msg(body: 'hello'));
      final firstChunk = Uint8List.sublistView(w, 0, w.length - 1);
      expect(f.add(firstChunk).toList(), isEmpty);
      final out = f
          .add(Uint8List.sublistView(w, w.length - 1, w.length))
          .toList();
      expect(out, hasLength(1));
      expect(out.single, w);
    });

    test('rejects an oversize header block', () {
      final f = SipStreamFramer(maxMessageBytes: 64);
      // 200 bytes of header soup with no CRLFCRLF terminator.
      final junk = 'X' * 200;
      expect(() => f.add(wire(junk)).toList(), throwsFormatException);
    });

    test('rejects non-numeric Content-Length', () {
      final f = SipStreamFramer();
      const bad =
          'OPTIONS sip:s SIP/2.0\r\n'
          'CSeq: 1 OPTIONS\r\n'
          'Content-Length: NaN\r\n'
          '\r\n';
      expect(() => f.add(wire(bad)).toList(), throwsFormatException);
    });
  });
}
