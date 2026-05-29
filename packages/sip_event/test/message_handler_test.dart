import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_event/sip_event.dart';
import 'package:test/test.dart';

const _parser = SipParser();

SipRequest _message({
  String method = 'MESSAGE',
  String ruri = 'sip:bob@example.com',
  String toUri = 'sip:bob@example.com',
  String fromUri = 'sip:alice@example.com',
  String callId = 'msg-c-1',
  int cseq = 1,
  String? contentType,
  String? body,
}) {
  final sb = StringBuffer()
    ..write('$method $ruri SIP/2.0\r\n')
    ..write('Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-$callId\r\n')
    ..write('Max-Forwards: 70\r\n')
    ..write('To: <$toUri>\r\n')
    ..write('From: <$fromUri>;tag=ftag\r\n')
    ..write('Call-ID: $callId\r\n')
    ..write('CSeq: $cseq $method\r\n');
  if (contentType != null) sb.write('Content-Type: $contentType\r\n');
  final bodyBytes = body == null ? const <int>[] : utf8.encode(body);
  sb.write('Content-Length: ${bodyBytes.length}\r\n\r\n');
  final headerBytes = utf8.encode(sb.toString());
  final all = Uint8List(headerBytes.length + bodyBytes.length)
    ..setRange(0, headerBytes.length, headerBytes)
    ..setRange(
      headerBytes.length,
      headerBytes.length + bodyBytes.length,
      bodyBytes,
    );
  return _parser.parse(all) as SipRequest;
}

SipResponse _parseResp(Uint8List b) => _parser.parse(b) as SipResponse;

void main() {
  group('MessageHandler', () {
    test('405 for non-MESSAGE method', () async {
      final h = MessageHandler();
      final out = await h.handle(_message(method: 'OPTIONS'));
      expect(out.statusCode, 405);
      final resp = _parseResp(out.wire);
      expect(resp.firstHeader('allow')?.value(), 'MESSAGE');
    });

    test('202 Accepted with no deliverer wired (queued)', () async {
      final h = MessageHandler();
      final out = await h.handle(
        _message(contentType: 'text/plain', body: 'hello'),
      );
      expect(out.statusCode, 202);
      expect(out.delivery, MessageDelivery.queued);
      expect(out.message?.fromAor, 'sip:alice@example.com');
      expect(out.message?.toAor, 'sip:bob@example.com');
      expect(utf8.decode(out.message!.body), 'hello');
    });

    test('200 OK when deliverer returns delivered', () async {
      IncomingMessage? captured;
      final h = MessageHandler(
        deliverer: (m) {
          captured = m;
          return MessageDelivery.delivered;
        },
      );
      final out = await h.handle(
        _message(contentType: 'text/plain', body: 'hi'),
      );
      expect(out.statusCode, 200);
      expect(out.delivery, MessageDelivery.delivered);
      expect(captured?.contentType, 'text/plain');
    });

    test('maps delivery enum to status codes', () async {
      Future<int> codeFor(MessageDelivery d) async {
        final h = MessageHandler(deliverer: (_) async => d);
        final o = await h.handle(
          _message(contentType: 'text/plain', body: 'x'),
        );
        return o.statusCode;
      }

      expect(await codeFor(MessageDelivery.unavailable), 480);
      expect(await codeFor(MessageDelivery.busy), 486);
      expect(await codeFor(MessageDelivery.forbidden), 403);
      expect(await codeFor(MessageDelivery.notFound), 404);
    });

    test('415 for unsupported content type with Accept header', () async {
      final h = MessageHandler(acceptedContentTypes: const {'text/plain'});
      final out = await h.handle(
        _message(contentType: 'application/xml', body: '<x/>'),
      );
      expect(out.statusCode, 415);
      expect(_parseResp(out.wire).firstHeader('accept')?.value(), 'text/plain');
    });

    test('content-type parameters are stripped before matching', () async {
      final h = MessageHandler(acceptedContentTypes: const {'text/plain'});
      final out = await h.handle(
        _message(contentType: 'text/plain; charset=utf-8', body: 'hi'),
      );
      expect(out.statusCode, 202);
    });

    test('413 when body exceeds maxBodyBytes', () async {
      final h = MessageHandler(maxBodyBytes: 10);
      final out = await h.handle(
        _message(contentType: 'text/plain', body: 'x' * 20),
      );
      expect(out.statusCode, 413);
    });

    test('400 when body present but Content-Type missing', () async {
      final h = MessageHandler();
      final out = await h.handle(_message(body: 'hi'));
      expect(out.statusCode, 400);
    });

    test('empty body accepted without Content-Type', () async {
      final h = MessageHandler();
      final out = await h.handle(_message());
      expect(out.statusCode, 202);
      expect(out.message?.body.length, 0);
    });

    test('deliverer is not invoked when content-type rejected', () async {
      var called = false;
      final h = MessageHandler(
        acceptedContentTypes: const {'text/plain'},
        deliverer: (_) {
          called = true;
          return MessageDelivery.delivered;
        },
      );
      final out = await h.handle(
        _message(contentType: 'application/xml', body: '<x/>'),
      );
      expect(out.statusCode, 415);
      expect(called, isFalse);
    });
  });
}
