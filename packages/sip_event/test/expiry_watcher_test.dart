import 'package:sip_event/sip_event.dart';
import 'package:test/test.dart';

Subscription _sub(
  String tag, {
  SubscriptionStateKind state = SubscriptionStateKind.active,
  required DateTime expiresAt,
}) => Subscription(
  id: SubscriptionId(
    callId: 'c-1',
    fromTag: 'f',
    toTag: tag,
    eventPackage: 'presence',
  ),
  subscriberAor: 'sip:alice@example.com',
  resourceAor: 'sip:bob@example.com',
  state: state,
  expiresAt: expiresAt,
  localCseq: 0,
  lastEventCseq: 1,
);

void main() {
  group('SubscriptionExpiryWatcher.tick', () {
    test('flips expired active subscriptions to terminated', () async {
      final store = InMemorySubscriptionStore();
      final now = DateTime.utc(2026, 6, 1, 12);
      await store.upsert(
        _sub('alive', expiresAt: now.add(const Duration(seconds: 30))),
      );
      await store.upsert(
        _sub('dead', expiresAt: now.subtract(const Duration(seconds: 1))),
      );
      final watcher = SubscriptionExpiryWatcher(store: store);

      final result = await watcher.tick(now);
      expect(result.expired, hasLength(1));
      expect(result.expired.single.id.toTag, 'dead');
      expect(result.expired.single.state, SubscriptionStateKind.terminated);
      expect(
        (await store.getById(result.expired.single.id))!.state,
        SubscriptionStateKind.terminated,
      );
    });

    test('flips at boundary (expiresAt == now)', () async {
      final store = InMemorySubscriptionStore();
      final now = DateTime.utc(2026, 6, 1, 12);
      await store.upsert(_sub('edge', expiresAt: now));
      final watcher = SubscriptionExpiryWatcher(store: store);
      final result = await watcher.tick(now);
      expect(result.expired, hasLength(1));
    });

    test('skips already-terminated rows', () async {
      final store = InMemorySubscriptionStore();
      final now = DateTime.utc(2026, 6, 1, 12);
      await store.upsert(
        _sub(
          'done',
          state: SubscriptionStateKind.terminated,
          expiresAt: now.subtract(const Duration(seconds: 1)),
        ),
      );
      final watcher = SubscriptionExpiryWatcher(store: store);
      final result = await watcher.tick(now);
      expect(result.expired, isEmpty);
    });

    test('sweeps terminated rows older than retention', () async {
      final store = InMemorySubscriptionStore();
      final now = DateTime.utc(2026, 6, 1, 12);
      await store.upsert(
        _sub(
          'stale',
          state: SubscriptionStateKind.terminated,
          expiresAt: now.subtract(const Duration(minutes: 5)),
        ),
      );
      await store.upsert(
        _sub(
          'fresh',
          state: SubscriptionStateKind.terminated,
          expiresAt: now.subtract(const Duration(seconds: 5)),
        ),
      );
      final watcher = SubscriptionExpiryWatcher(
        store: store,
        retention: const Duration(seconds: 32),
      );
      final result = await watcher.tick(now);
      expect(result.swept, 1);
      expect(store.debugSize, 1);
    });

    test('expired-then-swept across two ticks', () async {
      final store = InMemorySubscriptionStore();
      var now = DateTime.utc(2026, 6, 1, 12);
      await store.upsert(
        _sub('t', expiresAt: now.subtract(const Duration(seconds: 1))),
      );
      final watcher = SubscriptionExpiryWatcher(
        store: store,
        retention: const Duration(seconds: 10),
      );

      final first = await watcher.tick(now);
      expect(first.expired, hasLength(1));
      expect(first.swept, 0);

      now = now.add(const Duration(seconds: 20));
      final second = await watcher.tick(now);
      expect(second.expired, isEmpty);
      expect(second.swept, 1);
      expect(store.debugSize, 0);
    });
  });
}
