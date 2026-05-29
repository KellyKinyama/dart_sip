/// Persistence layer for dart_sip (ROADMAP P23, leg 1).
///
/// [Store] is a small async key/value contract with TTL, change
/// notifications, and CAS-style conditional writes. Backends ship
/// incrementally: [InMemoryStore] (leg 1), then SQLite, Postgres,
/// and Redis. Higher layers (registrar bindings, dispatcher state,
/// dialog records) target [Store] so they can swap backends without
/// touching call-flow code.
library;

export 'src/in_memory_store.dart';
export 'src/journaled_store.dart';
export 'src/store.dart';
export 'src/store_codec.dart';
