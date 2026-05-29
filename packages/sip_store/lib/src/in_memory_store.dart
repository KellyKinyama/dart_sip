import 'dart:async';

import 'store.dart';

class _Entry<V> {
  _Entry(this.value, this.expireAt);
  V value;
  DateTime? expireAt;
  bool isExpired(DateTime now) => expireAt != null && !expireAt!.isAfter(now);
}

/// Process-local [Store] backed by a plain map. TTL is enforced
/// lazily on access and by an optional background sweep.
///
/// Suitable for tests, single-isolate caches, and as a reference
/// for the networked backends shipping in later legs.
final class InMemoryStore<K, V> implements Store<K, V> {
  /// Build an in-memory store.
  ///
  /// [sweepInterval] (default `Duration(seconds: 30)`) controls how
  /// often a background timer scans for and emits [StoreDelete]
  /// events for expired entries. Pass `Duration.zero` to disable the
  /// sweep entirely (lazy expiration on access still applies).
  ///
  /// [clock] is injected to keep TTL tests deterministic; production
  /// callers should leave it `null` (defaults to `DateTime.now`).
  InMemoryStore({
    Duration sweepInterval = const Duration(seconds: 30),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    if (sweepInterval > Duration.zero) {
      _sweepTimer = Timer.periodic(sweepInterval, (_) => _sweep());
    }
  }

  final DateTime Function() _clock;
  final Map<K, _Entry<V>> _entries = <K, _Entry<V>>{};
  final StreamController<StoreEvent<K, V>> _changes =
      StreamController<StoreEvent<K, V>>.broadcast();
  Timer? _sweepTimer;
  bool _closed = false;

  void _checkOpen() {
    if (_closed) throw const StoreClosedException();
  }

  /// Drop expired entries and emit [StoreDelete] for each. Exposed
  /// for tests that want to force a sweep without waiting for the
  /// timer.
  void sweepNow() => _sweep();

  void _sweep() {
    if (_closed) return;
    final now = _clock();
    final removed = <K>[];
    _entries.removeWhere((k, e) {
      if (e.isExpired(now)) {
        removed.add(k);
        return true;
      }
      return false;
    });
    for (final k in removed) {
      _changes.add(StoreDelete<K, V>(k, cause: DeleteCause.expired));
    }
  }

  bool _evictIfExpired(K key) {
    final e = _entries[key];
    if (e == null) return false;
    if (e.isExpired(_clock())) {
      _entries.remove(key);
      _changes.add(StoreDelete<K, V>(key, cause: DeleteCause.expired));
      return true;
    }
    return false;
  }

  @override
  Future<V?> get(K key) async {
    _checkOpen();
    if (_evictIfExpired(key)) return null;
    return _entries[key]?.value;
  }

  @override
  Future<bool> has(K key) async {
    _checkOpen();
    if (_evictIfExpired(key)) return false;
    return _entries.containsKey(key);
  }

  @override
  Future<WriteResult> put(K key, V value, {Duration? ttl}) async {
    _checkOpen();
    final wasLive = _entries.containsKey(key) && !_evictIfExpired(key);
    final expireAt = ttl == null ? null : _clock().add(ttl);
    _entries[key] = _Entry<V>(value, expireAt);
    _changes.add(StorePut<K, V>(key, value, isUpdate: wasLive));
    return wasLive ? WriteResult.updated : WriteResult.inserted;
  }

  @override
  Future<WriteResult> putIfAbsent(K key, V value, {Duration? ttl}) async {
    _checkOpen();
    _evictIfExpired(key);
    if (_entries.containsKey(key)) return WriteResult.skipped;
    final expireAt = ttl == null ? null : _clock().add(ttl);
    _entries[key] = _Entry<V>(value, expireAt);
    _changes.add(StorePut<K, V>(key, value, isUpdate: false));
    return WriteResult.inserted;
  }

  @override
  Future<bool> delete(K key) async {
    _checkOpen();
    if (_evictIfExpired(key)) return false;
    if (!_entries.containsKey(key)) return false;
    _entries.remove(key);
    _changes.add(StoreDelete<K, V>(key, cause: DeleteCause.explicit));
    return true;
  }

  @override
  Future<int> size() async {
    _checkOpen();
    _sweep();
    return _entries.length;
  }

  @override
  Future<void> clear() async {
    _checkOpen();
    final keys = List<K>.from(_entries.keys);
    _entries.clear();
    for (final k in keys) {
      _changes.add(StoreDelete<K, V>(k, cause: DeleteCause.explicit));
    }
  }

  @override
  Future<Map<K, V>> snapshot() async {
    _checkOpen();
    _sweep();
    return <K, V>{for (final e in _entries.entries) e.key: e.value.value};
  }

  @override
  Stream<StoreEvent<K, V>> get changes => _changes.stream;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _sweepTimer?.cancel();
    _sweepTimer = null;
    _entries.clear();
    await _changes.close();
  }
}
