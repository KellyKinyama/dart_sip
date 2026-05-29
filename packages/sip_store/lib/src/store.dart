import 'package:meta/meta.dart';

/// Outcome of [Store.put] / [Store.putIfAbsent] / [Store.replace].
enum WriteResult {
  /// The entry was created (no prior value existed).
  inserted,

  /// An existing entry was overwritten.
  updated,

  /// The conditional precondition (absent / matching version) was
  /// not satisfied and the store was not mutated.
  skipped,
}

/// Reason a [StoreEvent.delete] was emitted.
enum DeleteCause {
  /// Caller invoked [Store.delete] / [Store.clear].
  explicit,

  /// Entry's TTL elapsed and a sweep removed it.
  expired,
}

/// Change notification emitted from [Store.changes].
sealed class StoreEvent<K, V> {
  const StoreEvent(this.key);
  final K key;
}

@immutable
final class StorePut<K, V> extends StoreEvent<K, V> {
  const StorePut(super.key, this.value, {required this.isUpdate});
  final V value;

  /// `true` if a prior value for [key] existed; `false` on insert.
  final bool isUpdate;
}

@immutable
final class StoreDelete<K, V> extends StoreEvent<K, V> {
  const StoreDelete(super.key, {required this.cause});
  final DeleteCause cause;
}

/// Thrown by [Store] methods after [Store.close] has completed.
class StoreClosedException implements Exception {
  const StoreClosedException();
  @override
  String toString() => 'StoreClosedException: store is closed';
}

/// Async key/value contract. Implementations are expected to be
/// safe to call concurrently — [InMemoryStore] is single-isolate so
/// ordering follows microtask order; networked backends serialise
/// per-key via the underlying engine.
abstract interface class Store<K, V> {
  /// Fetch the current value for [key], or `null` if missing or
  /// expired. Triggers lazy expiration if the entry's TTL elapsed.
  Future<V?> get(K key);

  /// `true` iff [key] is present and not expired.
  Future<bool> has(K key);

  /// Insert or overwrite [key]. Returns whether this was an insert
  /// ([WriteResult.inserted]) or update ([WriteResult.updated]).
  /// Optional [ttl] sets a per-entry expiration; `null` keeps the
  /// entry forever (or until explicitly deleted).
  Future<WriteResult> put(K key, V value, {Duration? ttl});

  /// Insert only if [key] is currently absent / expired. Returns
  /// [WriteResult.inserted] on success, [WriteResult.skipped] when a
  /// live value exists.
  Future<WriteResult> putIfAbsent(K key, V value, {Duration? ttl});

  /// Remove [key]. Returns `true` if it existed (and was deleted),
  /// `false` if it was already absent / expired.
  Future<bool> delete(K key);

  /// Number of live (non-expired) entries.
  Future<int> size();

  /// Remove every entry; emits a [StoreDelete] per cleared key.
  Future<void> clear();

  /// Snapshot of every live (non-expired) entry, in insertion order
  /// for implementations that preserve it.
  Future<Map<K, V>> snapshot();

  /// Broadcast stream of mutations. Late subscribers do not replay
  /// historical events.
  Stream<StoreEvent<K, V>> get changes;

  /// Close the store and release resources. Subsequent operations
  /// throw [StoreClosedException]. Idempotent.
  Future<void> close();
}
