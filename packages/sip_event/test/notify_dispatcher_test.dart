import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_event/sip_event.dart';
import 'package:test/test.dart';

void main() {
  group('NotifyDispatcher', () {
    late InMemoryPublicationStore pubs;
    late InMemorySubscriptionStore subs;
    late NotifyComposer composer;
    final now = DateTime.utc(2026, 6, 1, 12);

    setUp(() {
      pubs = InMemoryPublicationStore();
      subs = InMemorySubscriptionStore();
      composer = NotifyComposer(store: subs);
    });

    Future<Subscription> seedSub(String tag, String resource) async {
      final s = Subscription(
        id: SubscriptionId(
          callId: 'c-$tag',
          fromTag: 'f-$tag',
          toTag: 't-$tag',
          eventPackage: 'presence',
          eventId: null,
        ),
        subscriberAor: 'sip:watcher-$tag@example.com',
        resourceAor: resource,
        state: SubscriptionStateKind.active,
        expiresAt: now.add(const Duration(hours: 1)),
        localCseq: 0,
        lastEventCseq: 1,
      );
      await subs.upsert(s);
      return s;
    }

    NotifyDialog dialogFor(Subscription s) => NotifyDialog(
      targetUri: SipUri.parse(s.subscriberAor),
      via: const ViaHeader(
        protocolName: 'SIP',
        protocolVersion: '2.0',
        transport: 'UDP',
        host: '127.0.0.1',
        port: 5060,
      ),
      localAddress: NameAddr.parse('<sip:notifier@127.0.0.1:5060>'),
      remoteAddress: NameAddr.parse('<${s.subscriberAor}>'),
      contact: NameAddr.parse('<sip:notifier@127.0.0.1:5060>'),
    );

    test('dispatches NOTIFY bytes to transport callback', () async {
      await pubs.put(
        Publication(
          etag: 'e',
          eventPackage: 'presence',
          resourceAor: 'sip:bob@example.com',
          contentType: 'application/pidf+xml',
          body: Uint8List.fromList(utf8.encode('<presence/>')),
          expiresAt: now.add(const Duration(minutes: 30)),
        ),
      );
      await seedSub('a', 'sip:bob@example.com');
      await seedSub('b', 'sip:bob@example.com');

      final agent = PresenceAgent(publications: pubs, subscriptions: subs);
      final plan = await agent.fanout('sip:bob@example.com');

      final sent = <(SipUri, Uint8List)>[];
      final dispatcher = NotifyDispatcher(
        composer: composer,
        dialogLookup: dialogFor,
        transport: (wire, target) async => sent.add((target, wire)),
      );

      final results = await dispatcher.dispatchAll(
        plan,
        event: const EventHeader(packageName: 'presence'),
        state: const SubscriptionStateHeader(
          kind: SubscriptionStateKind.active,
          expires: 3600,
        ),
      );

      expect(results.where((r) => r.sent).length, 2);
      expect(sent, hasLength(2));
      final firstWire = utf8.decode(sent.first.$2);
      expect(firstWire, startsWith('NOTIFY '));
      expect(firstWire, contains('Event: presence'));
      expect(firstWire, contains('Subscription-State: active;expires=3600'));
      expect(firstWire, contains('<presence/>'));
    });

    test('null dialogLookup skips dispatch with reason', () async {
      await seedSub('x', 'sip:bob@example.com');
      final plan = [
        PresenceFanoutEntry(
          subscription: (await subs.listByResource(
            'sip:bob@example.com',
          )).first,
          state: const PresenceState(),
        ),
      ];
      final dispatcher = NotifyDispatcher(
        composer: composer,
        dialogLookup: (_) => null,
        transport: (_, __) async => fail('transport must not be called'),
      );
      final r = await dispatcher.dispatchAll(
        plan,
        event: const EventHeader(packageName: 'presence'),
        state: const SubscriptionStateHeader(
          kind: SubscriptionStateKind.active,
          expires: 3600,
        ),
      );
      expect(r.single.sent, isFalse);
      expect(r.single.skippedReason, 'no-dialog');
    });

    test('bumps CSeq per dispatch', () async {
      final s = await seedSub('z', 'sip:bob@example.com');
      final dispatcher = NotifyDispatcher(
        composer: composer,
        dialogLookup: dialogFor,
        transport: (_, __) async {},
      );
      final entry = PresenceFanoutEntry(
        subscription: s,
        state: const PresenceState(),
      );
      await dispatcher.dispatch(
        entry: entry,
        event: const EventHeader(packageName: 'presence'),
        state: const SubscriptionStateHeader(
          kind: SubscriptionStateKind.active,
          expires: 3600,
        ),
      );
      await dispatcher.dispatch(
        entry: entry,
        event: const EventHeader(packageName: 'presence'),
        state: const SubscriptionStateHeader(
          kind: SubscriptionStateKind.active,
          expires: 3600,
        ),
      );
      final after = await subs.getById(s.id);
      expect(after?.localCseq, 2);
    });
  });
}
