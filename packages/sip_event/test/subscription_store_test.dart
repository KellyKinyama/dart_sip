import 'package:sip_event/sip_event.dart';
import 'package:test/test.dart';

SubscriptionId _id(String tag) => SubscriptionId(
  callId: 'c-1',
  fromTag: 'ftag',
  toTag: tag,
  eventPackage: 'presence',
);

Subscription _sub(
  String tag, {
  SubscriptionStateKind state = SubscriptionStateKind.active,
  DateTime? expiresAt,
}) => Subscription(
  id: _id(tag),
  subscriberAor: 'sip:alice@example.com',
  resourceAor: 'sip:bob@example.com',
  state: state,
  expiresAt: expiresAt ?? DateTime.utc(2030),
  localCseq: 0,
  lastEventCseq: 1,
);

void main() {
  group('InMemorySubscriptionStore', () {
    late InMemorySubscriptionStore store;
    setUp(() => store = InMemorySubscriptionStore());

    test('upsert + getById round-trips', () async {
      final s = _sub('t1');
      await store.upsert(s);
      expect(await store.getById(s.id), same(s));
    });

    test('listByResource excludes terminated', () async {
      await store.upsert(_sub('t1'));
      await store.upsert(_sub('t2', state: SubscriptionStateKind.terminated));
      final live = await store.listByResource('sip:bob@example.com');
      expect(live, hasLength(1));
      expect(live.single.id.toTag, 't1');
    });

    test('bumpCseq increments monotonically', () async {
      final s = _sub('t1');
      await store.upsert(s);
      expect(await store.bumpCseq(s.id), 1);
      expect(await store.bumpCseq(s.id), 2);
      expect((await store.getById(s.id))!.localCseq, 2);
    });

    test('bumpCseq returns null for unknown id', () async {
      expect(await store.bumpCseq(_id('missing')), isNull);
    });

    test('sweep removes only terminated rows older than cutoff', () async {
      await store.upsert(
        _sub(
          't1',
          state: SubscriptionStateKind.terminated,
          expiresAt: DateTime.utc(2020),
        ),
      );
      await store.upsert(
        _sub(
          't2',
          state: SubscriptionStateKind.terminated,
          expiresAt: DateTime.utc(2099),
        ),
      );
      await store.upsert(_sub('t3')); // active
      final dropped = await store.sweep(DateTime.utc(2025));
      expect(dropped, 1);
      expect(store.debugSize, 2);
    });
  });
}
