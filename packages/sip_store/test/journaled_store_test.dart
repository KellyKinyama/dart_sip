@Tags(['unit'])
library;

import 'dart:io';

import 'package:sip_store/sip_store.dart';
import 'package:test/test.dart';

Directory _mkTmp() => Directory.systemTemp.createTempSync('sip_store_journal_');

void main() {
  group('JournaledStore — basic ops', () {
    late Directory tmp;
    late String path;

    setUp(() {
      tmp = _mkTmp();
      path = '${tmp.path}/store.log';
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('put / get / delete via the in-memory hot path', () async {
      final s = await JournaledStore.open<String>(
        path,
        codec: const StringStoreCodec(),
        sweepInterval: Duration.zero,
      );
      expect(await s.put('a', 'one'), WriteResult.inserted);
      expect(await s.get('a'), 'one');
      expect(await s.put('a', 'two'), WriteResult.updated);
      expect(await s.delete('a'), isTrue);
      expect(await s.get('a'), isNull);
      await s.close();
    });

    test('survives reopen (replay)', () async {
      final a = await JournaledStore.open<int>(
        path,
        codec: const IntStoreCodec(),
        sweepInterval: Duration.zero,
      );
      await a.put('x', 1);
      await a.put('y', 2);
      await a.put('x', 3); // overwrite
      await a.delete('y');
      await a.close();

      final b = await JournaledStore.open<int>(
        path,
        codec: const IntStoreCodec(),
        sweepInterval: Duration.zero,
      );
      expect(await b.snapshot(), {'x': 3});
      await b.close();
    });

    test('JSON codec round-trips structured values', () async {
      final s = await JournaledStore.open<Map<String, dynamic>>(
        path,
        codec: const JsonStoreCodec<Map<String, dynamic>>(),
        sweepInterval: Duration.zero,
      );
      await s.put('reg:alice', {'contact': 'sip:a@1.2.3.4', 'q': 0.8});
      await s.close();

      final r = await JournaledStore.open<Map<String, dynamic>>(
        path,
        codec: const JsonStoreCodec<Map<String, dynamic>>(),
        sweepInterval: Duration.zero,
      );
      expect(await r.get('reg:alice'), {'contact': 'sip:a@1.2.3.4', 'q': 0.8});
      await r.close();
    });
  });

  group('JournaledStore — TTL', () {
    late Directory tmp;
    late String path;

    setUp(() {
      tmp = _mkTmp();
      path = '${tmp.path}/ttl.log';
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('expired entries are not replayed', () async {
      // Use real wall-clock with a very short TTL so the replay sees
      // them as past.
      final a = await JournaledStore.open<String>(
        path,
        codec: const StringStoreCodec(),
        sweepInterval: Duration.zero,
      );
      await a.put('short', 'gone', ttl: const Duration(microseconds: 1));
      await a.put('long', 'kept', ttl: const Duration(hours: 1));
      await a.close();
      await Future<void>.delayed(const Duration(milliseconds: 5));

      final b = await JournaledStore.open<String>(
        path,
        codec: const StringStoreCodec(),
        sweepInterval: Duration.zero,
      );
      expect(await b.get('short'), isNull);
      expect(await b.get('long'), 'kept');
      await b.close();
    });
  });

  group('JournaledStore — compaction', () {
    late Directory tmp;
    late String path;

    setUp(() {
      tmp = _mkTmp();
      path = '${tmp.path}/compact.log';
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('compact shrinks file to one line per live key', () async {
      final s = await JournaledStore.open<int>(
        path,
        codec: const IntStoreCodec(),
        sweepInterval: Duration.zero,
        autoCompactThreshold: 0, // manual only
      );
      for (var i = 0; i < 50; i++) {
        await s.put('k', i);
      }
      await s.put('other', 99);
      expect(s.journalLineCount, 51);
      await s.compact();
      expect(s.journalLineCount, 2);
      expect(await s.snapshot(), {'k': 49, 'other': 99});
      await s.close();

      // Reopen and confirm contents survive compaction.
      final r = await JournaledStore.open<int>(
        path,
        codec: const IntStoreCodec(),
        sweepInterval: Duration.zero,
      );
      expect(await r.snapshot(), {'k': 49, 'other': 99});
      await r.close();
    });

    test('auto-compaction kicks in past threshold', () async {
      final s = await JournaledStore.open<int>(
        path,
        codec: const IntStoreCodec(),
        sweepInterval: Duration.zero,
        autoCompactThreshold: 5,
      );
      for (var i = 0; i < 30; i++) {
        await s.put('k', i);
      }
      // Auto compaction should have triggered at least once; line
      // count must be far below 30 (and >= live size = 1).
      expect(s.journalLineCount, lessThan(30));
      expect(s.journalLineCount, greaterThanOrEqualTo(1));
      expect(await s.get('k'), 29);
      await s.close();
    });
  });

  group('JournaledStore — durability of torn tail', () {
    late Directory tmp;
    late String path;

    setUp(() {
      tmp = _mkTmp();
      path = '${tmp.path}/torn.log';
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('garbage tail line is skipped on replay', () async {
      final a = await JournaledStore.open<String>(
        path,
        codec: const StringStoreCodec(),
        sweepInterval: Duration.zero,
      );
      await a.put('k', 'v');
      await a.close();
      // Simulate a crash mid-write: append half a JSON line.
      await File(
        path,
      ).writeAsString('{"op":"p","k":"x","v":"incompl', mode: FileMode.append);

      final b = await JournaledStore.open<String>(
        path,
        codec: const StringStoreCodec(),
        sweepInterval: Duration.zero,
      );
      expect(await b.snapshot(), {'k': 'v'});
      await b.close();
    });
  });

  group('JournaledStore — close', () {
    test('operations after close throw', () async {
      final tmp = _mkTmp();
      try {
        final s = await JournaledStore.open<String>(
          '${tmp.path}/c.log',
          codec: const StringStoreCodec(),
          sweepInterval: Duration.zero,
        );
        await s.close();
        expect(() => s.get('k'), throwsA(isA<StoreClosedException>()));
        expect(() => s.put('k', 'v'), throwsA(isA<StoreClosedException>()));
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });
}
