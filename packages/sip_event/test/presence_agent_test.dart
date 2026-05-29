import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_event/sip_event.dart';
import 'package:test/test.dart';

void main() {
  group('PresenceAgent', () {
    late InMemoryPublicationStore pubs;
    late InMemorySubscriptionStore subs;
    late PresenceAgent agent;
    final now = DateTime.utc(2026, 6, 1, 12);

    setUp(() {
      pubs = InMemoryPublicationStore();
      subs = InMemorySubscriptionStore();
      agent = PresenceAgent(publications: pubs, subscriptions: subs);
    });

    Future<void> seedSub(String id, String resource) async {
      await subs.upsert(
        Subscription(
          id: SubscriptionId(
            callId: 'c-$id',
            fromTag: 'f-$id',
            toTag: 't-$id',
            eventPackage: 'presence',
            eventId: null,
          ),
          subscriberAor: 'sip:watcher-$id@example.com',
          resourceAor: resource,
          state: SubscriptionStateKind.active,
          expiresAt: now.add(const Duration(hours: 1)),
          localCseq: 0,
          lastEventCseq: 1,
        ),
      );
    }

    test('empty publications yields empty state per subscriber', () async {
      await seedSub('a', 'sip:bob@example.com');
      final plan = await agent.fanout('sip:bob@example.com');
      expect(plan, hasLength(1));
      expect(plan.first.state.isEmpty, isTrue);
    });

    test('latest-wins composer picks furthest expiresAt', () async {
      await pubs.put(
        Publication(
          etag: 'old',
          eventPackage: 'presence',
          resourceAor: 'sip:bob@example.com',
          contentType: 'text/plain',
          body: Uint8List.fromList(utf8.encode('OLD')),
          expiresAt: now.add(const Duration(minutes: 5)),
        ),
      );
      await pubs.put(
        Publication(
          etag: 'new',
          eventPackage: 'presence',
          resourceAor: 'sip:bob@example.com',
          contentType: 'text/plain',
          body: Uint8List.fromList(utf8.encode('NEW')),
          expiresAt: now.add(const Duration(minutes: 30)),
        ),
      );
      await seedSub('w', 'sip:bob@example.com');

      final plan = await agent.fanout('sip:bob@example.com');
      expect(plan, hasLength(1));
      expect(utf8.decode(plan.first.state.body!), 'NEW');
    });

    test('fans out to every active subscriber', () async {
      await pubs.put(
        Publication(
          etag: 'e',
          eventPackage: 'presence',
          resourceAor: 'sip:bob@example.com',
          contentType: 'application/pidf+xml',
          body: Uint8List.fromList(utf8.encode('<x/>')),
          expiresAt: now.add(const Duration(minutes: 30)),
        ),
      );
      await seedSub('a', 'sip:bob@example.com');
      await seedSub('b', 'sip:bob@example.com');
      await seedSub('c', 'sip:other@example.com');

      final plan = await agent.fanout('sip:bob@example.com');
      expect(plan, hasLength(2));
    });

    test('mergePidfPublications merges tuples', () async {
      const pidfA =
          '<?xml version="1.0" encoding="UTF-8"?>'
          '<presence xmlns="urn:ietf:params:xml:ns:pidf" '
          'entity="pres:bob@example.com">'
          '<tuple id="t1"><status><basic>open</basic></status></tuple>'
          '</presence>';
      const pidfB =
          '<?xml version="1.0" encoding="UTF-8"?>'
          '<presence xmlns="urn:ietf:params:xml:ns:pidf" '
          'entity="pres:bob@example.com">'
          '<tuple id="t2"><status><basic>closed</basic></status></tuple>'
          '</presence>';
      await pubs.put(
        Publication(
          etag: 'a',
          eventPackage: 'presence',
          resourceAor: 'sip:bob@example.com',
          contentType: 'application/pidf+xml',
          body: Uint8List.fromList(utf8.encode(pidfA)),
          expiresAt: now.add(const Duration(minutes: 30)),
        ),
      );
      await pubs.put(
        Publication(
          etag: 'b',
          eventPackage: 'presence',
          resourceAor: 'sip:bob@example.com',
          contentType: 'application/pidf+xml',
          body: Uint8List.fromList(utf8.encode(pidfB)),
          expiresAt: now.add(const Duration(minutes: 30)),
        ),
      );
      final merged = PresenceAgent(
        publications: pubs,
        subscriptions: subs,
        composer: mergePidfPublications,
      );
      await seedSub('w', 'sip:bob@example.com');

      final plan = await merged.fanout('sip:bob@example.com');
      final body = utf8.decode(plan.first.state.body!);
      expect(body, contains('id="t1"'));
      expect(body, contains('id="t2"'));
      expect(plan.first.state.contentType, 'application/pidf+xml');
    });
  });

  group('SubscriptionStore.listForkSiblings', () {
    test('groups siblings by Call-ID + from-tag + package', () async {
      final store = InMemorySubscriptionStore();
      final now = DateTime.utc(2026, 6, 1);
      Subscription mk(String toTag, {String pkg = 'presence'}) => Subscription(
        id: SubscriptionId(
          callId: 'shared-call',
          fromTag: 'shared-ftag',
          toTag: toTag,
          eventPackage: pkg,
          eventId: null,
        ),
        subscriberAor: 'sip:w@x',
        resourceAor: 'sip:r@x',
        state: SubscriptionStateKind.active,
        expiresAt: now.add(const Duration(hours: 1)),
        localCseq: 0,
        lastEventCseq: 1,
      );
      await store.upsert(mk('t1'));
      await store.upsert(mk('t2'));
      await store.upsert(mk('t3', pkg: 'dialog'));

      final siblings = await store.listForkSiblings(
        callId: 'shared-call',
        fromTag: 'shared-ftag',
        eventPackage: 'presence',
      );
      expect(siblings.map((s) => s.id.toTag).toSet(), {'t1', 't2'});
    });
  });
}
