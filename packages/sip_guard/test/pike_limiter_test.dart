@Tags(['unit'])
library;

import 'dart:io';

import 'package:sip_guard/sip_guard.dart';
import 'package:sip_store/sip_store.dart';
import 'package:test/test.dart';

void main() {
  group('PikeLimiter — in-memory backing', () {
    late DateTime now;
    late InMemoryStore<String, PikeRecord> store;
    late PikeLimiter limiter;

    setUp(() {
      now = DateTime(2026, 6, 1, 12);
      store = InMemoryStore<String, PikeRecord>(
        sweepInterval: Duration.zero,
        clock: () => now,
      );
      limiter = PikeLimiter(
        store: store,
        samplingWindow: const Duration(seconds: 10),
        maxHitsPerWindow: 3,
        holdTime: const Duration(seconds: 30),
        clock: () => now,
      );
    });
    tearDown(() => store.close());

    test('allows hits up to threshold', () async {
      for (var i = 0; i < 3; i++) {
        expect(await limiter.check('1.2.3.4'), isA<RateAllow>());
      }
    });

    test('blocks the over-threshold hit with overThreshold reason', () async {
      for (var i = 0; i < 3; i++) {
        await limiter.check('1.2.3.4');
      }
      final d = await limiter.check('1.2.3.4');
      expect(d, isA<RateBlocked>());
      final b = d as RateBlocked;
      expect(b.reason, BlockReason.overThreshold);
      expect(b.retryAfter, const Duration(seconds: 30));
    });

    test('stays in alarm until holdTime elapses', () async {
      // Trip.
      for (var i = 0; i < 4; i++) {
        await limiter.check('attacker');
      }
      // Inside hold: blocked.
      now = now.add(const Duration(seconds: 10));
      var d = await limiter.check('attacker');
      expect(d, isA<RateBlocked>());
      expect((d as RateBlocked).reason, BlockReason.inAlarm);
      expect(d.retryAfter, const Duration(seconds: 20));

      // After hold expires: allowed and counter reset.
      now = now.add(const Duration(seconds: 21));
      d = await limiter.check('attacker');
      expect(d, isA<RateAllow>());
      final rec = await limiter.peek('attacker');
      expect(rec!.count, 1);
      expect(rec.alarmUntil, isNull);
    });

    test('window slides — slow traffic never trips', () async {
      for (var i = 0; i < 10; i++) {
        expect(await limiter.check('slow'), isA<RateAllow>());
        now = now.add(const Duration(seconds: 11)); // beyond window
      }
    });

    test('independent keys do not interfere', () async {
      for (var i = 0; i < 4; i++) {
        await limiter.check('noisy');
      }
      expect(await limiter.check('quiet'), isA<RateAllow>());
      expect(await limiter.check('noisy'), isA<RateBlocked>());
    });

    test('reset clears all state', () async {
      for (var i = 0; i < 4; i++) {
        await limiter.check('a');
      }
      await limiter.reset();
      expect(await limiter.peek('a'), isNull);
      expect(await limiter.check('a'), isA<RateAllow>());
    });
  });

  group('PikeLimiter — persists across journaled-store reopen', () {
    test('alarm survives restart', () async {
      final tmp = Directory.systemTemp.createTempSync('sip_guard_pike_');
      try {
        final path = '${tmp.path}/pike.log';
        final now = DateTime(2026, 6, 1, 12);

        // First run: trip the alarm.
        final s1 = await JournaledStore.open<PikeRecord>(
          path,
          codec: const PikeRecordCodec(),
          sweepInterval: Duration.zero,
          clock: () => now,
        );
        final l1 = PikeLimiter(
          store: s1,
          samplingWindow: const Duration(seconds: 10),
          maxHitsPerWindow: 2,
          holdTime: const Duration(seconds: 60),
          clock: () => now,
        );
        for (var i = 0; i < 3; i++) {
          await l1.check('attacker');
        }
        final rec1 = await l1.peek('attacker');
        expect(rec1!.alarmUntil, isNotNull);
        await s1.close();

        // Second run: still in alarm at the same wall-clock instant.
        final s2 = await JournaledStore.open<PikeRecord>(
          path,
          codec: const PikeRecordCodec(),
          sweepInterval: Duration.zero,
          clock: () => now,
        );
        final l2 = PikeLimiter(
          store: s2,
          samplingWindow: const Duration(seconds: 10),
          maxHitsPerWindow: 2,
          holdTime: const Duration(seconds: 60),
          clock: () => now,
        );
        final d = await l2.check('attacker');
        expect(d, isA<RateBlocked>());
        expect((d as RateBlocked).reason, BlockReason.inAlarm);
        await s2.close();
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });
}
