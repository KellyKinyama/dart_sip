import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'pidf.dart';
import 'publication_store.dart';
import 'subscription.dart';
import 'subscription_store.dart';

/// Composed body to push out as NOTIFY for a resource.
@immutable
final class PresenceState {
  const PresenceState({this.body, this.contentType});
  final Uint8List? body;
  final String? contentType;

  bool get isEmpty => body == null || body!.isEmpty;
}

/// Pluggable composition strategy. The default
/// [PresenceAgent.latestPublicationWins] picks the publication with
/// the furthest [Publication.expiresAt]; [mergePidfPublications]
/// merges every PIDF tuple under the same `<presence>` root.
typedef PresenceComposer =
    PresenceState Function(String resourceAor, List<Publication> publications);

/// One row of an outbound NOTIFY fan-out — a subscription paired
/// with the body that should be transmitted to it.
@immutable
final class PresenceFanoutEntry {
  const PresenceFanoutEntry({required this.subscription, required this.state});
  final Subscription subscription;
  final PresenceState state;
}

/// Outbound presence user agent (RFC 3856 §6.3).
///
/// Joins a [PublicationStore] (state submitted by EPAs via PUBLISH)
/// to a [SubscriptionStore] (active watchers) and emits a fan-out
/// plan whenever upstream state changes. Wire emission is left to
/// the caller — [NotifyComposer] needs per-dialog Via/Contact/route
/// metadata that lives in the dialog layer, not in `sip_event`.
final class PresenceAgent {
  PresenceAgent({
    required this.publications,
    required this.subscriptions,
    PresenceComposer? composer,
  }) : _composer = composer ?? latestPublicationWins;

  final PublicationStore publications;
  final SubscriptionStore subscriptions;
  final PresenceComposer _composer;

  /// Compute the fan-out plan for [resourceAor]: read every current
  /// publication, run the composer, then pair the resulting body
  /// with every non-terminated subscription watching the resource.
  Future<List<PresenceFanoutEntry>> fanout(String resourceAor) async {
    final pubs = await publications.listByResource(resourceAor);
    final state = _composer(resourceAor, pubs);
    final subs = await subscriptions.listByResource(resourceAor);
    return [
      for (final s in subs) PresenceFanoutEntry(subscription: s, state: state),
    ];
  }

  /// Pick the publication whose [Publication.expiresAt] is furthest
  /// in the future and forward its body verbatim. Yields an empty
  /// [PresenceState] when no publication exists (caller should send
  /// a terminating NOTIFY).
  static PresenceState latestPublicationWins(
    String resourceAor,
    List<Publication> pubs,
  ) {
    if (pubs.isEmpty) return const PresenceState();
    final latest = pubs.reduce(
      (a, b) => a.expiresAt.isAfter(b.expiresAt) ? a : b,
    );
    return PresenceState(body: latest.body, contentType: latest.contentType);
  }
}

/// Merge every PIDF publication under [resourceAor] into one
/// `<presence>` document. Falls back to
/// [PresenceAgent.latestPublicationWins] if any publication isn't
/// PIDF or fails to parse.
PresenceState mergePidfPublications(
  String resourceAor,
  List<Publication> pubs,
) {
  if (pubs.isEmpty) return const PresenceState();
  final docs = <PidfDocument>[];
  for (final p in pubs) {
    if (!p.contentType.toLowerCase().startsWith('application/pidf+xml')) {
      return PresenceAgent.latestPublicationWins(resourceAor, pubs);
    }
    try {
      docs.add(PidfDocument.parseBytes(p.body));
    } on FormatException {
      return PresenceAgent.latestPublicationWins(resourceAor, pubs);
    }
  }
  final merged = PidfDocument(
    entity: docs.first.entity,
    tuples: [for (final d in docs) ...d.tuples],
    note: docs.first.note,
  );
  return PresenceState(
    body: Uint8List.fromList(utf8.encode(merged.toXmlString())),
    contentType: 'application/pidf+xml',
  );
}
