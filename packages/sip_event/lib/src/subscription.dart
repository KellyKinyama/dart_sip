import 'package:meta/meta.dart';

import 'subscription_state.dart';

/// Identity of a single subscription dialog.
///
/// Per RFC 6665 §4.4.1 a subscription is uniquely identified by the
/// triple (Call-ID, local tag, remote tag) plus the Event header's
/// `(package, id)` pair. Multiple subscriptions to the same resource
/// inside one dialog are disambiguated by the `id` Event parameter.
@immutable
final class SubscriptionId {
  const SubscriptionId({
    required this.callId,
    required this.fromTag,
    required this.toTag,
    required this.eventPackage,
    this.eventId,
  });

  final String callId;
  final String fromTag;
  final String toTag;
  final String eventPackage;
  final String? eventId;

  @override
  bool operator ==(Object other) =>
      other is SubscriptionId &&
      other.callId == callId &&
      other.fromTag == fromTag &&
      other.toTag == toTag &&
      other.eventPackage == eventPackage &&
      other.eventId == eventId;

  @override
  int get hashCode =>
      Object.hash(callId, fromTag, toTag, eventPackage, eventId);

  @override
  String toString() =>
      'SubscriptionId($eventPackage${eventId == null ? '' : '/$eventId'} '
      'callId=$callId tags=$fromTag/$toTag)';
}

/// RFC 6665 subscription record. Immutable — every state change
/// produces a new instance so consumers can compare via `identical`.
@immutable
final class Subscription {
  const Subscription({
    required this.id,
    required this.subscriberAor,
    required this.resourceAor,
    required this.state,
    required this.expiresAt,
    required this.localCseq,
    required this.lastEventCseq,
  });

  final SubscriptionId id;

  /// AOR of the subscriber (the From URI on the inbound SUBSCRIBE).
  final String subscriberAor;

  /// AOR of the resource being watched (the Request-URI / To URI).
  final String resourceAor;

  /// Lifecycle phase. See [SubscriptionStateKind].
  final SubscriptionStateKind state;

  /// Wall-clock instant at which this subscription expires (regardless
  /// of `state`; `terminated` subs carry the wall-clock at termination).
  final DateTime expiresAt;

  /// Local CSeq counter for outbound NOTIFYs.
  final int localCseq;

  /// CSeq of the inbound SUBSCRIBE that last refreshed this record.
  final int lastEventCseq;

  Subscription copyWith({
    SubscriptionStateKind? state,
    DateTime? expiresAt,
    int? localCseq,
    int? lastEventCseq,
  }) => Subscription(
    id: id,
    subscriberAor: subscriberAor,
    resourceAor: resourceAor,
    state: state ?? this.state,
    expiresAt: expiresAt ?? this.expiresAt,
    localCseq: localCseq ?? this.localCseq,
    lastEventCseq: lastEventCseq ?? this.lastEventCseq,
  );
}

/// Capability descriptor for one event package (RFC 6665 §4.4).
///
/// A package binds an event-token (e.g. `presence`) to its allowed
/// range of subscription durations and to the policy decisions
/// callers may want to override (e.g. authorization). Body
/// composition (PIDF for presence, dialog-info XML for `dialog`,
/// etc.) is intentionally NOT here in leg 1 — composition is the
/// caller's responsibility when emitting a NOTIFY.
abstract interface class EventPackage {
  /// Event token, lower-case (RFC 6665 §4.4 — package name).
  String get name;

  /// Default `Expires` value returned in 200 OK when the request
  /// omits one (RFC 6665 §4.1.2.1).
  int get defaultExpires;

  /// Minimum `Expires` the server will tolerate. SUBSCRIBE with a
  /// smaller value MAY be rejected with 423 Interval Too Brief
  /// (RFC 6665 §4.1.2.2).
  int get minExpires;

  /// Hard cap the server will silently clamp to.
  int get maxExpires;
}

/// Convenience implementation for tests and trivial deployments.
@immutable
final class StaticEventPackage implements EventPackage {
  const StaticEventPackage({
    required this.name,
    this.defaultExpires = 3600,
    this.minExpires = 60,
    this.maxExpires = 86400,
  });

  @override
  final String name;
  @override
  final int defaultExpires;
  @override
  final int minExpires;
  @override
  final int maxExpires;
}

/// Lookup table for [EventPackage]s, keyed on lower-case package name.
final class EventPackageRegistry {
  EventPackageRegistry();

  final Map<String, EventPackage> _byName = <String, EventPackage>{};

  void register(EventPackage pkg) {
    final n = pkg.name.toLowerCase();
    if (_byName.containsKey(n)) {
      throw StateError('event package $n already registered');
    }
    _byName[n] = pkg;
  }

  EventPackage? lookup(String name) => _byName[name.toLowerCase()];

  Iterable<String> get registeredNames => _byName.keys;
}
