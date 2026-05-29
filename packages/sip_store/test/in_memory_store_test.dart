@Tags(['unit'])
library;

import 'package:sip_store/sip_store.dart';
import 'package:test/test.dart';

void main() {
  group('InMemoryStore — basic ops', () {
    late InMemoryStore<String, int> store;
    setUp(
      () => store = InMemoryStore<String, int>(sweepInterval: Duration.zero),
    );
    tearDown(() => store.close());

    test('get on missing key returns null', () async {
      expect(await store.get('absent'), isNull);
      expect(await store.has('absent'), isFalse);
      expect(await store.size(), 0);
    });

    test('put inserts then updates', () async {
      expect(await store.put('a', 1), WriteResult.inserted);
      expect(await store.get('a'), 1);
      expect(await store.has('a'), isTrue);
      expect(await store.size(), 1);
      expect(await store.put('a', 2), WriteResult.updated);
      expect(await store.get('a'), 2);
    });

    test('delete reports prior presence', () async {
      await store.put('a', 1);
      expect(await store.delete('a'), isTrue);
      expect(await store.delete('a'), isFalse);
      expect(await store.get('a'), isNull);
    });

    test('putIfAbsent skips existing live values', () async {
      expect(await store.putIfAbsent('a', 1), WriteResult.inserted);
      expect(await store.putIfAbsent('a', 2), WriteResult.skipped);
      expect(await store.get('a'), 1);
    });

    test('clear removes everything', () async {
      await store.put('a', 1);
      await store.put('b', 2);
      await store.clear();
      expect(await store.size(), 0);
      expect(await store.snapshot(), isEmpty);
    });

    test('snapshot returns a copy', () async {
      await store.put('a', 1);
      await store.put('b', 2);
      final snap = await store.snapshot();
      expect(snap, {'a': 1, 'b': 2});
      snap['c'] = 3;
      expect(await store.snapshot(), {'a': 1, 'b': 2});
    });
  });

  group('InMemoryStore — TTL', () {
    test('lazy expiration on get with manual clock', () async {
      var t = DateTime(2026, 1, 1);
      final s = InMemoryStore<String, int>(
        sweepInterval: Duration.zero,
        clock: () => t,
      );
      await s.put('k', 1, ttl: const Duration(seconds: 10));
      expect(await s.get('k'), 1);
      t = t.add(const Duration(seconds: 11));
      expect(await s.get('k'), isNull);
      expect(await s.has('k'), isFalse);
      await s.close();
    });

    test('sweepNow emits expired delete events', () async {
      var t = DateTime(2026, 1, 1);
      final s = InMemoryStore<String, int>(
        sweepInterval: Duration.zero,
        clock: () => t,
      );
      final events = <StoreEvent<String, int>>[];
      final sub = s.changes.listen(events.add);
      await s.put('a', 1, ttl: const Duration(seconds: 5));
      await s.put('b', 2); // no ttl
      t = t.add(const Duration(seconds: 6));
      s.sweepNow();
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      final deletes = events
          .whereType<StoreDelete<String, int>>()
          .where((e) => e.cause == DeleteCause.expired)
          .toList();
      expect(deletes.map((e) => e.key), ['a']);
      expect(await s.get('b'), 2);
      await s.close();
    });

    test('putIfAbsent succeeds after expiration', () async {
      var t = DateTime(2026, 1, 1);
      final s = InMemoryStore<String, int>(
        sweepInterval: Duration.zero,
        clock: () => t,
      );
      await s.put('k', 1, ttl: const Duration(seconds: 1));
      t = t.add(const Duration(seconds: 2));
      expect(await s.putIfAbsent('k', 9), WriteResult.inserted);
      expect(await s.get('k'), 9);
      await s.close();
    });
  });

  group('InMemoryStore — change stream', () {
    test('emits insert / update / delete in order', () async {
      final s = InMemoryStore<String, int>(sweepInterval: Duration.zero);
      final events = <StoreEvent<String, int>>[];
      final sub = s.changes.listen(events.add);
      await s.put('a', 1);
      await s.put('a', 2);
      await s.delete('a');
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      await s.close();
      expect(events, hasLength(3));
      expect(events[0], isA<StorePut<String, int>>());
      expect((events[0] as StorePut<String, int>).isUpdate, isFalse);
      expect((events[1] as StorePut<String, int>).isUpdate, isTrue);
      final del = events[2] as StoreDelete<String, int>;
      expect(del.cause, DeleteCause.explicit);
    });

    test('clear emits one delete per cleared key', () async {
      final s = InMemoryStore<String, int>(sweepInterval: Duration.zero);
      await s.put('a', 1);
      await s.put('b', 2);
      final events = <StoreEvent<String, int>>[];
      final sub = s.changes.listen(events.add);
      await s.clear();
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      await s.close();
      expect(events.whereType<StoreDelete<String, int>>(), hasLength(2));
    });
  });

  group('InMemoryStore — close semantics', () {
    test('operations after close throw StoreClosedException', () async {
      final s = InMemoryStore<String, int>(sweepInterval: Duration.zero);
      await s.put('a', 1);
      await s.close();
      expect(() => s.get('a'), throwsA(isA<StoreClosedException>()));
      expect(() => s.put('a', 2), throwsA(isA<StoreClosedException>()));
      expect(() => s.delete('a'), throwsA(isA<StoreClosedException>()));
    });

    test('close is idempotent', () async {
      final s = InMemoryStore<String, int>(sweepInterval: Duration.zero);
      await s.close();
      await s.close();
    });
  });
}
