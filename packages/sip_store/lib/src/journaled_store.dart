import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'in_memory_store.dart';
import 'store.dart';
import 'store_codec.dart';

/// A [Store] that mirrors every mutation to a single append-only
/// JSON-line journal so the data set survives process restarts.
///
/// The log is one record per line; each record is a JSON object:
///
/// * `{"op":"p","k":"...","v":"...","e":<epochMicros>?}` — put
/// * `{"op":"d","k":"..."}` — delete
///
/// On [open] the journal is replayed deterministically. Entries
/// whose `e` (expireAt) is already past at replay time are dropped
/// (and not re-emitted). Keys overwritten by later records resolve
/// to the latest value. The in-memory hot path is an embedded
/// [InMemoryStore] — read latency matches the memory backend.
///
/// [compact] atomically rewrites the journal as the current snapshot
/// (one `put` line per live entry), reclaiming space after long-lived
/// stores accumulate dead writes. A background auto-compact threshold
/// is configurable via [autoCompactThreshold].
///
/// Single-writer: at most one process should hold the journal open
/// at a time. Concurrent writers will silently corrupt each other —
/// add OS-level locking (or move to the network backends in legs 3-4)
/// if you need multi-writer durability.
final class JournaledStore<V> implements Store<String, V> {
  JournaledStore._(
    this._inner,
    this._codec,
    this._path,
    this._sink, {
    required int autoCompactThreshold,
  }) : _autoCompactThreshold = autoCompactThreshold;

  /// Open (or create) a journaled store at [path].
  ///
  /// Replays existing journal entries into the in-memory backing
  /// store, then opens an append sink. [codec] is used to serialise
  /// values to / from journal lines.
  ///
  /// [autoCompactThreshold] — when the live journal-line count grows
  /// past this many entries beyond the live key count, the journal is
  /// rewritten automatically on the next mutation. Set to `0` to
  /// disable auto-compaction. Default `1024`.
  static Future<JournaledStore<V>> open<V>(
    String path, {
    required StoreCodec<V> codec,
    Duration sweepInterval = const Duration(seconds: 30),
    DateTime Function()? clock,
    int autoCompactThreshold = 1024,
  }) async {
    final inner = InMemoryStore<String, V>(
      sweepInterval: sweepInterval,
      clock: clock,
    );
    final file = File(path);
    if (await file.exists()) {
      await _replay(file, inner, codec, clock ?? DateTime.now);
    } else {
      await file.parent.create(recursive: true);
    }
    final sink = file.openWrite(mode: FileMode.writeOnlyAppend);
    return JournaledStore._(
      inner,
      codec,
      path,
      sink,
      autoCompactThreshold: autoCompactThreshold,
    );
  }

  final InMemoryStore<String, V> _inner;
  final StoreCodec<V> _codec;
  final String _path;
  IOSink _sink;
  final int _autoCompactThreshold;
  int _journalLines = 0;
  bool _closed = false;

  /// Path of the underlying journal file.
  String get path => _path;

  /// Current number of physical lines written to the journal — useful
  /// in tests / metrics. Reset after [compact].
  int get journalLineCount => _journalLines;

  static Future<void> _replay<V>(
    File file,
    InMemoryStore<String, V> inner,
    StoreCodec<V> codec,
    DateTime Function() clock,
  ) async {
    final now = clock();
    final stream = file
        .openRead()
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    await for (final line in stream) {
      if (line.isEmpty) continue;
      final Map<String, dynamic> rec;
      try {
        rec = jsonDecode(line) as Map<String, dynamic>;
      } on FormatException {
        // Tolerate a torn tail (crash mid-write); skip it.
        continue;
      }
      final op = rec['op'] as String?;
      final key = rec['k'] as String?;
      if (op == null || key == null) continue;
      if (op == 'd') {
        await inner.delete(key);
      } else if (op == 'p') {
        final raw = rec['v'] as String?;
        if (raw == null) continue;
        final expireMicros = rec['e'] as int?;
        if (expireMicros != null) {
          final exp = DateTime.fromMicrosecondsSinceEpoch(expireMicros);
          if (!exp.isAfter(now)) continue;
          await inner.put(key, codec.decode(raw), ttl: exp.difference(now));
        } else {
          await inner.put(key, codec.decode(raw));
        }
      }
    }
  }

  void _checkOpen() {
    if (_closed) throw const StoreClosedException();
  }

  Future<void> _writeLine(Map<String, Object?> rec) async {
    _sink.writeln(jsonEncode(rec));
    _journalLines++;
    await _sink.flush();
  }

  Future<void> _maybeAutoCompact() async {
    if (_autoCompactThreshold <= 0) return;
    final size = await _inner.size();
    if (_journalLines - size > _autoCompactThreshold) {
      await compact();
    }
  }

  /// Rewrite the journal as the current snapshot, atomically
  /// swapping it in place. Safe to call at any time.
  Future<void> compact() async {
    _checkOpen();
    final snap = await _inner.snapshot();
    final tmp = File('$_path.compact-${DateTime.now().microsecondsSinceEpoch}');
    final sink = tmp.openWrite();
    var lines = 0;
    for (final entry in snap.entries) {
      sink.writeln(
        jsonEncode({
          'op': 'p',
          'k': entry.key,
          'v': _codec.encode(entry.value),
        }),
      );
      lines++;
    }
    await sink.flush();
    await sink.close();
    await _sink.close();
    await tmp.rename(_path);
    _sink = File(_path).openWrite(mode: FileMode.writeOnlyAppend);
    _journalLines = lines;
  }

  @override
  Future<V?> get(String key) {
    _checkOpen();
    return _inner.get(key);
  }

  @override
  Future<bool> has(String key) {
    _checkOpen();
    return _inner.has(key);
  }

  @override
  Future<WriteResult> put(String key, V value, {Duration? ttl}) async {
    _checkOpen();
    final result = await _inner.put(key, value, ttl: ttl);
    final rec = <String, Object?>{
      'op': 'p',
      'k': key,
      'v': _codec.encode(value),
    };
    if (ttl != null) {
      rec['e'] = DateTime.now().add(ttl).microsecondsSinceEpoch;
    }
    await _writeLine(rec);
    await _maybeAutoCompact();
    return result;
  }

  @override
  Future<WriteResult> putIfAbsent(String key, V value, {Duration? ttl}) async {
    _checkOpen();
    final result = await _inner.putIfAbsent(key, value, ttl: ttl);
    if (result == WriteResult.inserted) {
      final rec = <String, Object?>{
        'op': 'p',
        'k': key,
        'v': _codec.encode(value),
      };
      if (ttl != null) {
        rec['e'] = DateTime.now().add(ttl).microsecondsSinceEpoch;
      }
      await _writeLine(rec);
      await _maybeAutoCompact();
    }
    return result;
  }

  @override
  Future<bool> delete(String key) async {
    _checkOpen();
    final hit = await _inner.delete(key);
    if (hit) {
      await _writeLine({'op': 'd', 'k': key});
      await _maybeAutoCompact();
    }
    return hit;
  }

  @override
  Future<int> size() {
    _checkOpen();
    return _inner.size();
  }

  @override
  Future<void> clear() async {
    _checkOpen();
    final keys = (await _inner.snapshot()).keys.toList();
    await _inner.clear();
    for (final k in keys) {
      _sink.writeln(jsonEncode({'op': 'd', 'k': k}));
      _journalLines++;
    }
    await _sink.flush();
    await _maybeAutoCompact();
  }

  @override
  Future<Map<String, V>> snapshot() {
    _checkOpen();
    return _inner.snapshot();
  }

  @override
  Stream<StoreEvent<String, V>> get changes => _inner.changes;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sink.flush();
    await _sink.close();
    await _inner.close();
  }
}
