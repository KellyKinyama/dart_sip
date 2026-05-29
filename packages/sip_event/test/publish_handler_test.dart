import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_event/sip_event.dart';
import 'package:test/test.dart';

const _parser = SipParser();

SipRequest _publish({
  String ruri = 'sip:bob@example.com',
  String toUri = 'sip:bob@example.com',
  String fromUri = 'sip:alice@example.com',
  String callId = 'pub-c-1',
  int cseq = 1,
  String fromTag = 'ftag',
  String? event = 'presence',
  String? ifMatch,
  int? expires,
  String? contentType,
  String? body,
}) {
  final sb = StringBuffer()
    ..write('PUBLISH $ruri SIP/2.0\r\n')
    ..write('Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-$callId\r\n')
    ..write('Max-Forwards: 70\r\n')
    ..write('To: <$toUri>\r\n')
    ..write('From: <$fromUri>;tag=$fromTag\r\n')
    ..write('Call-ID: $callId\r\n')
    ..write('CSeq: $cseq PUBLISH\r\n');
  if (event != null) sb.write('Event: $event\r\n');
  if (ifMatch != null) sb.write('SIP-If-Match: $ifMatch\r\n');
  if (expires != null) sb.write('Expires: $expires\r\n');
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
  group('InMemoryPublicationStore', () {
    test('put / getByEtag / removeByEtag scoped per package', () async {
      final store = InMemoryPublicationStore();
      final p = Publication(
        etag: 'e1',
        eventPackage: 'presence',
        resourceAor: 'sip:a@x',
        contentType: 'application/pidf+xml',
        body: Uint8List.fromList(utf8.encode('<p/>')),
        expiresAt: DateTime.utc(2030),
      );
      await store.put(p);
      expect(
        (await store.getByEtag(eventPackage: 'presence', etag: 'e1'))?.etag,
        'e1',
      );
      expect(await store.getByEtag(eventPackage: 'other', etag: 'e1'), isNull);
      expect(
        await store.removeByEtag(eventPackage: 'presence', etag: 'e1'),
        isTrue,
      );
      expect(store.debugSize, 0);
    });

    test('sweep drops rows at or before now', () async {
      final store = InMemoryPublicationStore();
      final now = DateTime.utc(2026, 6, 1);
      await store.put(
        Publication(
          etag: 'fresh',
          eventPackage: 'presence',
          resourceAor: 'sip:a@x',
          contentType: 'application/pidf+xml',
          body: Uint8List(0),
          expiresAt: now.add(const Duration(seconds: 60)),
        ),
      );
      await store.put(
        Publication(
          etag: 'gone',
          eventPackage: 'presence',
          resourceAor: 'sip:a@x',
          contentType: 'application/pidf+xml',
          body: Uint8List(0),
          expiresAt: now,
        ),
      );
      expect(await store.sweep(now), 1);
      expect(store.debugSize, 1);
    });
  });

  group('PublishHandler', () {
    late InMemoryPublicationStore store;
    late EventPackageRegistry registry;
    late DateTime now;
    var etagCounter = 0;
    late PublishHandler handler;

    setUp(() {
      store = InMemoryPublicationStore();
      registry = EventPackageRegistry()
        ..register(
          const StaticEventPackage(
            name: 'presence',
            defaultExpires: 3600,
            minExpires: 60,
            maxExpires: 7200,
          ),
        );
      now = DateTime.utc(2026, 6, 1, 12);
      etagCounter = 0;
      handler = PublishHandler(
        registry: registry,
        store: store,
        clock: () => now,
        etagGenerator: () => 'etag-${++etagCounter}',
      );
    });

    test('initial publish returns 200 with new SIP-ETag', () async {
      final out = await handler.handle(
        _publish(
          contentType: 'application/pidf+xml',
          body: '<presence/>',
          expires: 600,
        ),
      );
      expect(out.statusCode, 200);
      expect(out.isInitial, isTrue);
      final resp = _parseResp(out.wire);
      expect(resp.firstHeader('sip-etag')?.value(), 'etag-1');
      expect(resp.firstHeader('expires')?.value(), '600');
      expect(out.publication?.etag, 'etag-1');
      expect(store.debugSize, 1);
    });

    test('uses package defaultExpires when Expires omitted', () async {
      final out = await handler.handle(
        _publish(contentType: 'application/pidf+xml', body: '<presence/>'),
      );
      expect(out.statusCode, 200);
      expect(_parseResp(out.wire).firstHeader('expires')?.value(), '3600');
    });

    test('clamps Expires to maxExpires', () async {
      final out = await handler.handle(
        _publish(
          contentType: 'application/pidf+xml',
          body: '<presence/>',
          expires: 99999,
        ),
      );
      expect(_parseResp(out.wire).firstHeader('expires')?.value(), '7200');
    });

    test('refresh rotates ETag and extends expiresAt', () async {
      final first = await handler.handle(
        _publish(
          contentType: 'application/pidf+xml',
          body: '<presence/>',
          expires: 600,
        ),
      );
      final etag1 = first.publication!.etag;

      now = now.add(const Duration(minutes: 5));
      final refresh = await handler.handle(
        _publish(ifMatch: etag1, expires: 1200),
      );
      expect(refresh.statusCode, 200);
      expect(refresh.isRefresh, isTrue);
      expect(refresh.publication?.etag, isNot(etag1));
      expect(
        refresh.publication?.expiresAt,
        now.add(const Duration(seconds: 1200)),
      );
      expect(store.debugSize, 1);
      // Old etag is gone.
      expect(
        await store.getByEtag(eventPackage: 'presence', etag: etag1),
        isNull,
      );
    });

    test('modify replaces body and rotates ETag', () async {
      final first = await handler.handle(
        _publish(
          contentType: 'application/pidf+xml',
          body: '<presence>v1</presence>',
          expires: 600,
        ),
      );
      final etag1 = first.publication!.etag;

      final modify = await handler.handle(
        _publish(
          ifMatch: etag1,
          contentType: 'application/pidf+xml',
          body: '<presence>v2</presence>',
          expires: 600,
        ),
      );
      expect(modify.statusCode, 200);
      expect(modify.isModify, isTrue);
      expect(modify.publication?.etag, isNot(etag1));
      expect(utf8.decode(modify.publication!.body), '<presence>v2</presence>');
    });

    test('remove deletes publication and returns no SIP-ETag', () async {
      final first = await handler.handle(
        _publish(
          contentType: 'application/pidf+xml',
          body: '<presence/>',
          expires: 600,
        ),
      );
      final etag1 = first.publication!.etag;

      final remove = await handler.handle(_publish(ifMatch: etag1, expires: 0));
      expect(remove.statusCode, 200);
      expect(remove.removed, isTrue);
      final resp = _parseResp(remove.wire);
      expect(resp.firstHeader('sip-etag'), isNull);
      expect(store.debugSize, 0);
    });

    test('412 when SIP-If-Match references unknown ETag', () async {
      final out = await handler.handle(_publish(ifMatch: 'nope', expires: 600));
      expect(out.statusCode, 412);
    });

    test('412 when If-Matched publication has expired', () async {
      final first = await handler.handle(
        _publish(
          contentType: 'application/pidf+xml',
          body: '<presence/>',
          expires: 600,
        ),
      );
      final etag1 = first.publication!.etag;

      now = now.add(const Duration(hours: 1));
      final refresh = await handler.handle(
        _publish(ifMatch: etag1, expires: 600),
      );
      expect(refresh.statusCode, 412);
    });

    test('489 Bad Event for unregistered package', () async {
      final out = await handler.handle(
        _publish(
          event: 'dialog',
          contentType: 'application/pidf+xml',
          body: '<x/>',
        ),
      );
      expect(out.statusCode, 489);
    });

    test('423 Interval Too Brief when expires < minExpires', () async {
      final out = await handler.handle(
        _publish(
          contentType: 'application/pidf+xml',
          body: '<presence/>',
          expires: 10,
        ),
      );
      expect(out.statusCode, 423);
      expect(_parseResp(out.wire).firstHeader('min-expires')?.value(), '60');
    });

    test('400 when body present but Content-Type missing', () async {
      final out = await handler.handle(_publish(body: '<presence/>'));
      expect(out.statusCode, 400);
    });

    test('400 when neither body nor SIP-If-Match', () async {
      final out = await handler.handle(_publish(expires: 600));
      expect(out.statusCode, 400);
    });

    test('400 when Event header missing', () async {
      final out = await handler.handle(
        _publish(
          event: null,
          contentType: 'application/pidf+xml',
          body: '<presence/>',
        ),
      );
      expect(out.statusCode, 400);
    });

    test('405 for non-PUBLISH method', () async {
      final req =
          _parser.parse(
                Uint8List.fromList(
                  utf8.encode(
                    'OPTIONS sip:x SIP/2.0\r\n'
                    'Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z\r\n'
                    'To: <sip:x>\r\nFrom: <sip:x>;tag=f\r\nCall-ID: c\r\n'
                    'CSeq: 1 OPTIONS\r\nContent-Length: 0\r\n\r\n',
                  ),
                ),
              )
              as SipRequest;
      final out = await handler.handle(req);
      expect(out.statusCode, 405);
    });

    test('listByResource returns the live publication', () async {
      await handler.handle(
        _publish(
          contentType: 'application/pidf+xml',
          body: '<presence/>',
          expires: 600,
        ),
      );
      final live = await store.listByResource('sip:bob@example.com');
      expect(live, hasLength(1));
    });
  });
}
