import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_event/sip_event.dart';
import 'package:test/test.dart';

const _parser = SipParser();

SipRequest _subscribe({
  required String ruri,
  required String toUri,
  required String fromUri,
  required String callId,
  required int cseq,
  String fromTag = 'ftag',
  String? toTag,
  String? event,
  int? expires,
}) {
  final sb = StringBuffer()
    ..write('SUBSCRIBE $ruri SIP/2.0\r\n')
    ..write('Via: SIP/2.0/UDP 127.0.0.1:6001;branch=z9hG4bK-$callId\r\n')
    ..write('Max-Forwards: 70\r\n')
    ..write('To: <$toUri>${toTag == null ? '' : ';tag=$toTag'}\r\n')
    ..write('From: <$fromUri>;tag=$fromTag\r\n')
    ..write('Call-ID: $callId\r\n')
    ..write('CSeq: $cseq SUBSCRIBE\r\n');
  if (event != null) {
    sb.write('Event: $event\r\n');
  }
  if (expires != null) {
    sb.write('Expires: $expires\r\n');
  }
  sb.write('Contact: <sip:alice@127.0.0.1:6001>\r\n');
  sb.write('Content-Length: 0\r\n\r\n');
  return _parser.parse(Uint8List.fromList(utf8.encode(sb.toString())))
      as SipRequest;
}

SipResponse _parseResp(Uint8List bytes) => _parser.parse(bytes) as SipResponse;

void main() {
  group('SubscribeHandler', () {
    late InMemorySubscriptionStore store;
    late EventPackageRegistry registry;
    late DateTime now;
    late SubscribeHandler handler;

    setUp(() {
      store = InMemorySubscriptionStore();
      registry = EventPackageRegistry()
        ..register(
          const StaticEventPackage(
            name: 'presence',
            defaultExpires: 600,
            minExpires: 60,
            maxExpires: 3600,
          ),
        );
      now = DateTime.utc(2026, 6, 1, 12);
      handler = SubscribeHandler(
        registry: registry,
        store: store,
        contact: '<sip:notifier@127.0.0.1:5060>',
        clock: () => now,
        toTagGenerator: () => 'srv',
      );
    });

    test('rejects non-SUBSCRIBE with 405 + Allow', () async {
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
      final resp = _parseResp(out.wire);
      expect(resp.firstHeader('allow')?.value(), contains('SUBSCRIBE'));
    });

    test('400 when Event header is missing', () async {
      final out = await handler.handle(
        _subscribe(
          ruri: 'sip:bob@example.com',
          toUri: 'sip:bob@example.com',
          fromUri: 'sip:alice@example.com',
          callId: 'c-1',
          cseq: 1,
        ),
      );
      expect(out.statusCode, 400);
    });

    test('489 Bad Event when package is not registered', () async {
      final out = await handler.handle(
        _subscribe(
          ruri: 'sip:bob@example.com',
          toUri: 'sip:bob@example.com',
          fromUri: 'sip:alice@example.com',
          callId: 'c-1',
          cseq: 1,
          event: 'dialog',
        ),
      );
      expect(out.statusCode, 489);
      final resp = _parseResp(out.wire);
      expect(resp.firstHeader('allow-events')?.value(), 'presence');
    });

    test('423 Interval Too Brief when expires < minExpires', () async {
      final out = await handler.handle(
        _subscribe(
          ruri: 'sip:bob@example.com',
          toUri: 'sip:bob@example.com',
          fromUri: 'sip:alice@example.com',
          callId: 'c-1',
          cseq: 1,
          event: 'presence',
          expires: 10,
        ),
      );
      expect(out.statusCode, 423);
      final resp = _parseResp(out.wire);
      expect(resp.firstHeader('min-expires')?.value(), '60');
    });

    test('initial SUBSCRIBE creates active subscription and 200 OK', () async {
      final out = await handler.handle(
        _subscribe(
          ruri: 'sip:bob@example.com',
          toUri: 'sip:bob@example.com',
          fromUri: 'sip:alice@example.com',
          callId: 'c-1',
          cseq: 1,
          event: 'presence',
          expires: 600,
        ),
      );
      expect(out.statusCode, 200);
      expect(out.isInitial, isTrue);
      expect(out.subscription?.state, SubscriptionStateKind.active);
      expect(out.subscription?.id.toTag, 'srv');
      final resp = _parseResp(out.wire);
      expect(resp.firstHeader('expires')?.value(), '600');
      expect(
        resp.firstHeader('contact')?.value(),
        '<sip:notifier@127.0.0.1:5060>',
      );
      expect(resp.firstHeader('to')?.value(), contains(';tag=srv'));
    });

    test('uses package default when Expires header omitted', () async {
      final out = await handler.handle(
        _subscribe(
          ruri: 'sip:bob@example.com',
          toUri: 'sip:bob@example.com',
          fromUri: 'sip:alice@example.com',
          callId: 'c-1',
          cseq: 1,
          event: 'presence',
        ),
      );
      expect(out.statusCode, 200);
      expect(_parseResp(out.wire).firstHeader('expires')?.value(), '600');
    });

    test('refresh SUBSCRIBE updates expiresAt and lastEventCseq', () async {
      final first = await handler.handle(
        _subscribe(
          ruri: 'sip:bob@example.com',
          toUri: 'sip:bob@example.com',
          fromUri: 'sip:alice@example.com',
          callId: 'c-1',
          cseq: 1,
          event: 'presence',
          expires: 600,
        ),
      );
      expect(first.statusCode, 200);

      now = now.add(const Duration(minutes: 5));
      final refresh = await handler.handle(
        _subscribe(
          ruri: 'sip:bob@example.com',
          toUri: 'sip:bob@example.com',
          fromUri: 'sip:alice@example.com',
          callId: 'c-1',
          cseq: 2,
          toTag: 'srv',
          event: 'presence',
          expires: 1200,
        ),
      );
      expect(refresh.statusCode, 200);
      expect(refresh.isRefresh, isTrue);
      expect(refresh.subscription?.lastEventCseq, 2);
      expect(
        refresh.subscription?.expiresAt,
        now.add(const Duration(seconds: 1200)),
      );
    });

    test('refresh against missing subscription -> 481', () async {
      final out = await handler.handle(
        _subscribe(
          ruri: 'sip:bob@example.com',
          toUri: 'sip:bob@example.com',
          fromUri: 'sip:alice@example.com',
          callId: 'c-1',
          cseq: 9,
          toTag: 'srv',
          event: 'presence',
          expires: 600,
        ),
      );
      expect(out.statusCode, 481);
    });

    test('Expires:0 terminates the subscription', () async {
      final first = await handler.handle(
        _subscribe(
          ruri: 'sip:bob@example.com',
          toUri: 'sip:bob@example.com',
          fromUri: 'sip:alice@example.com',
          callId: 'c-1',
          cseq: 1,
          event: 'presence',
          expires: 600,
        ),
      );
      expect(first.statusCode, 200);
      final terminate = await handler.handle(
        _subscribe(
          ruri: 'sip:bob@example.com',
          toUri: 'sip:bob@example.com',
          fromUri: 'sip:alice@example.com',
          callId: 'c-1',
          cseq: 2,
          toTag: 'srv',
          event: 'presence',
          expires: 0,
        ),
      );
      expect(terminate.statusCode, 200);
      expect(terminate.isTermination, isTrue);
      expect(terminate.subscription?.state, SubscriptionStateKind.terminated);
    });
  });

  group('NotifyComposer', () {
    test(
      'emits NOTIFY with Event + Subscription-State and bumped CSeq',
      () async {
        final store = InMemorySubscriptionStore();
        const id = SubscriptionId(
          callId: 'c-1',
          fromTag: 'ftag',
          toTag: 'srv',
          eventPackage: 'presence',
        );
        await store.upsert(
          Subscription(
            id: id,
            subscriberAor: 'sip:alice@example.com',
            resourceAor: 'sip:bob@example.com',
            state: SubscriptionStateKind.active,
            expiresAt: DateTime.utc(2026, 6, 1, 13),
            localCseq: 0,
            lastEventCseq: 1,
          ),
        );

        final composer = NotifyComposer(store: store);
        final via = ViaHeader(
          protocolName: 'SIP',
          protocolVersion: '2.0',
          transport: 'UDP',
          host: '127.0.0.1',
          port: 5060,
          params: SipParams.fromEntries(const [
            MapEntry('branch', 'z9hG4bK-notify-1'),
          ]),
        );
        final msg = await composer.compose(
          subscriptionId: id,
          targetUri: SipUri.parse('sip:alice@10.0.0.1:5060'),
          via: via,
          localAddress: NameAddr(
            uri: SipUri.parse('sip:notifier@example.com'),
            hasAngleBrackets: true,
            params: SipParams.fromEntries(const [MapEntry('tag', 'srv')]),
          ),
          remoteAddress: NameAddr(
            uri: SipUri.parse('sip:alice@example.com'),
            hasAngleBrackets: true,
            params: SipParams.fromEntries(const [MapEntry('tag', 'ftag')]),
          ),
          contact: NameAddr(
            uri: SipUri.parse('sip:notifier@127.0.0.1:5060'),
            hasAngleBrackets: true,
          ),
          event: const EventHeader(packageName: 'presence'),
          state: const SubscriptionStateHeader(
            kind: SubscriptionStateKind.active,
            expires: 3600,
          ),
          body: Uint8List.fromList(utf8.encode('<presence/>')),
          contentType: 'application/pidf+xml',
        );

        expect(msg, isNotNull);
        expect(msg!.cseq, 1);
        final req = _parser.parse(msg.wire) as SipRequest;
        expect(req.method, 'NOTIFY');
        expect(req.firstHeader('event')?.value(), 'presence');
        expect(
          req.firstHeader('subscription-state')?.value(),
          'active;expires=3600',
        );
        expect(req.firstHeader('cseq')?.value(), '1 NOTIFY');
        expect(
          req.firstHeader('content-type')?.value(),
          'application/pidf+xml',
        );
        // From/To swap: NOTIFY's From is us (srv), To is subscriber (ftag).
        expect(req.firstHeader('from')?.value(), contains(';tag=srv'));
        expect(req.firstHeader('to')?.value(), contains(';tag=ftag'));
      },
    );

    test('returns null when subscription is gone', () async {
      final store = InMemorySubscriptionStore();
      final composer = NotifyComposer(store: store);
      const id = SubscriptionId(
        callId: 'gone',
        fromTag: 'f',
        toTag: 't',
        eventPackage: 'presence',
      );
      final via = ViaHeader(
        protocolName: 'SIP',
        protocolVersion: '2.0',
        transport: 'UDP',
        host: '127.0.0.1',
        port: 5060,
        params: SipParams.fromEntries(const [MapEntry('branch', 'z9hG4bK-x')]),
      );
      final msg = await composer.compose(
        subscriptionId: id,
        targetUri: SipUri.parse('sip:alice@10.0.0.1:5060'),
        via: via,
        localAddress: NameAddr(
          uri: SipUri.parse('sip:notifier@example.com'),
          hasAngleBrackets: true,
        ),
        remoteAddress: NameAddr(
          uri: SipUri.parse('sip:alice@example.com'),
          hasAngleBrackets: true,
        ),
        contact: NameAddr(
          uri: SipUri.parse('sip:notifier@127.0.0.1:5060'),
          hasAngleBrackets: true,
        ),
        event: const EventHeader(packageName: 'presence'),
        state: const SubscriptionStateHeader(
          kind: SubscriptionStateKind.terminated,
          reasonRaw: 'noresource',
        ),
      );
      expect(msg, isNull);
    });
  });
}
