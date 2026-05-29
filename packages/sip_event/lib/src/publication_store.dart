import 'dart:typed_data';

import 'package:meta/meta.dart';

/// A single RFC 3903 publication held by an ESC (Event State
/// Compositor). Identified on the wire by [etag]; the store keys
/// state by `(eventPackage, etag)` so etags can collide across
/// packages without ambiguity (the spec recommends global
/// uniqueness; the type allows scoping for defence-in-depth).
@immutable
final class Publication {
  const Publication({
    required this.etag,
    required this.eventPackage,
    required this.resourceAor,
    required this.contentType,
    required this.body,
    required this.expiresAt,
  });

  final String etag;
  final String eventPackage;
  final String resourceAor;
  final String contentType;
  final Uint8List body;
  final DateTime expiresAt;

  Publication copyWith({
    String? etag,
    String? contentType,
    Uint8List? body,
    DateTime? expiresAt,
  }) => Publication(
    etag: etag ?? this.etag,
    eventPackage: eventPackage,
    resourceAor: resourceAor,
    contentType: contentType ?? this.contentType,
    body: body ?? this.body,
    expiresAt: expiresAt ?? this.expiresAt,
  );
}

/// Storage for [Publication]s. Implementations MUST allow concurrent
/// reads with at-most-one writer per etag.
abstract interface class PublicationStore {
  /// Resolve an etag presented in `SIP-If-Match`. Returns `null` if
  /// the etag is unknown or expired. The store SHOULD itself reject
  /// matches against rows whose `expiresAt` has passed even when
  /// [sweep] hasn't yet evicted them — RFC 3903 §6 calls this out.
  Future<Publication?> getByEtag({
    required String eventPackage,
    required String etag,
  });

  /// Insert or replace a publication keyed by `(eventPackage, etag)`.
  Future<Publication> put(Publication publication);

  /// Remove a publication. Returns `true` if a row was deleted.
  Future<bool> removeByEtag({
    required String eventPackage,
    required String etag,
  });

  /// All live publications for a resource. Notifiers fan these out
  /// to subscribers (the ESC merges multiple PIDF documents per
  /// RFC 3903 §6.5 — the merge policy is package-specific).
  Future<List<Publication>> listByResource(String resourceAor);

  /// Drop publications whose `expiresAt` is at or before [now].
  Future<int> sweep(DateTime now);
}

final class InMemoryPublicationStore implements PublicationStore {
  InMemoryPublicationStore();

  final Map<String, Publication> _byKey = {};

  String _key(String eventPackage, String etag) => '$eventPackage\u0000$etag';

  @override
  Future<Publication?> getByEtag({
    required String eventPackage,
    required String etag,
  }) async => _byKey[_key(eventPackage, etag)];

  @override
  Future<Publication> put(Publication publication) async {
    _byKey[_key(publication.eventPackage, publication.etag)] = publication;
    return publication;
  }

  @override
  Future<bool> removeByEtag({
    required String eventPackage,
    required String etag,
  }) async => _byKey.remove(_key(eventPackage, etag)) != null;

  @override
  Future<List<Publication>> listByResource(String resourceAor) async => [
    for (final p in _byKey.values)
      if (p.resourceAor == resourceAor) p,
  ];

  @override
  Future<int> sweep(DateTime now) async {
    final drop = <String>[];
    for (final entry in _byKey.entries) {
      if (!entry.value.expiresAt.isAfter(now)) drop.add(entry.key);
    }
    for (final k in drop) {
      _byKey.remove(k);
    }
    return drop.length;
  }

  int get debugSize => _byKey.length;
}
