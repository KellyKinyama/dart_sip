import 'binding.dart';

/// Persistent (across requests) AOR → bindings store for a Registrar.
///
/// Implementations are responsible for:
///   * Replacing a binding whose `(aor, contactUriKey)` collides with
///     an existing one.
///   * Removing bindings only on explicit calls (no implicit expiry
///     in [get]; the [Registrar] filters expired entries on read and
///     calls [sweep] periodically).
abstract interface class LocationService {
  /// All currently-known bindings for [aor]. Includes expired entries —
  /// the caller filters by `expiresAt`.
  Future<List<Binding>> get(String aor);

  /// Insert or replace by `(aor, contactUriKey)`.
  Future<void> upsert(Binding binding);

  /// Remove a single binding by canonical key. Returns true if removed.
  Future<bool> remove(String aor, String contactUriKey);

  /// Remove all bindings for [aor] (`*` Contact wildcard).
  Future<void> removeAll(String aor);

  /// Drop entries with `expiresAt <= now`.
  Future<void> sweep(DateTime now);
}

/// Process-local [LocationService] backed by a `Map`. Suitable for
/// tests and single-process deployments.
final class InMemoryLocationService implements LocationService {
  final Map<String, Map<String, Binding>> _bindings =
      <String, Map<String, Binding>>{};

  @override
  Future<List<Binding>> get(String aor) async {
    final m = _bindings[aor];
    if (m == null || m.isEmpty) return const <Binding>[];
    return m.values.toList(growable: false);
  }

  @override
  Future<void> upsert(Binding binding) async {
    final m = _bindings.putIfAbsent(binding.aor, () => <String, Binding>{});
    m[binding.contactUriKey] = binding;
  }

  @override
  Future<bool> remove(String aor, String contactUriKey) async {
    final m = _bindings[aor];
    if (m == null) return false;
    final removed = m.remove(contactUriKey);
    if (m.isEmpty) _bindings.remove(aor);
    return removed != null;
  }

  @override
  Future<void> removeAll(String aor) async {
    _bindings.remove(aor);
  }

  @override
  Future<void> sweep(DateTime now) async {
    for (final aor in _bindings.keys.toList(growable: false)) {
      final m = _bindings[aor]!;
      m.removeWhere((_, b) => !b.expiresAt.isAfter(now));
      if (m.isEmpty) _bindings.remove(aor);
    }
  }

  /// Total binding count across all AORs (test helper).
  int get totalBindings =>
      _bindings.values.fold(0, (sum, m) => sum + m.length);
}
