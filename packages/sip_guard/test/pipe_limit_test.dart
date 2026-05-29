@Tags(['unit'])
library;

import 'package:sip_guard/sip_guard.dart';
import 'package:sip_store/sip_store.dart';
import 'package:test/test.dart';

void main() {
  group('TaildropPipe', () {
    late DateTime now;
    late InMemoryStore<String, TaildropState> store;
    late TaildropPipe pipe;

    setUp(() {
      now = DateTime(2026, 6, 1);
      store = InMemoryStore<String, TaildropState>(
        sweepInterval: Duration.zero,
        clock: () => now,
      );
      pipe = TaildropPipe(
        store: store,
        name: 'invite',
        limit: 3,
        period: const Duration(seconds: 10),
        clock: () => now,
      );
    });
    tearDown(() => store.close());

    test('allows up to limit then blocks', () async {
      for (var i = 0; i < 3; i++) {
        expect(await pipe.check(), isA<RateAllow>());
      }
      final d = await pipe.check();
      expect(d, isA<RateBlocked>());
      expect((d as RateBlocked).reason, BlockReason.overThreshold);
      expect(d.retryAfter, lessThanOrEqualTo(const Duration(seconds: 10)));
    });

    test('window roll-over re-allows traffic', () async {
      for (var i = 0; i < 4; i++) {
        await pipe.check();
      }
      now = now.add(const Duration(seconds: 11));
      expect(await pipe.check(), isA<RateAllow>());
    });

    test('reset clears state', () async {
      for (var i = 0; i < 4; i++) {
        await pipe.check();
      }
      await pipe.reset();
      expect(await pipe.check(), isA<RateAllow>());
    });
  });

  group('LeakyBucketPipe', () {
    late DateTime now;
    late InMemoryStore<String, LeakyBucketState> store;
    late LeakyBucketPipe pipe;

    setUp(() {
      now = DateTime(2026, 6, 1);
      store = InMemoryStore<String, LeakyBucketState>(
        sweepInterval: Duration.zero,
        clock: () => now,
      );
      pipe = LeakyBucketPipe(
        store: store,
        name: 'reg',
        capacity: 5,
        tokensPerSecond: 1,
        clock: () => now,
      );
    });
    tearDown(() => store.close());

    test('burst consumes capacity then blocks', () async {
      for (var i = 0; i < 5; i++) {
        expect(await pipe.check(), isA<RateAllow>());
      }
      final d = await pipe.check();
      expect(d, isA<RateBlocked>());
      // ~1 second wait for 1 token at 1/s
      expect(
        (d as RateBlocked).retryAfter.inMilliseconds,
        inInclusiveRange(900, 1100),
      );
    });

    test('refills at configured rate', () async {
      for (var i = 0; i < 5; i++) {
        await pipe.check();
      }
      // Empty bucket; advance 3s → 3 tokens available.
      now = now.add(const Duration(seconds: 3));
      for (var i = 0; i < 3; i++) {
        expect(await pipe.check(), isA<RateAllow>());
      }
      expect(await pipe.check(), isA<RateBlocked>());
    });

    test('refill never exceeds capacity', () async {
      // Drain one, idle for an hour, ensure only `capacity` allowed.
      await pipe.check();
      now = now.add(const Duration(hours: 1));
      for (var i = 0; i < 5; i++) {
        expect(await pipe.check(), isA<RateAllow>());
      }
      expect(await pipe.check(), isA<RateBlocked>());
    });
  });
}
