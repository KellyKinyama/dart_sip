import 'subscription.dart';
import 'subscription_state.dart';

/// Server-side subscription persistence (RFC 6665 §4.4).
///
/// Implementations MUST be safe to use across asynchronous turns: the
/// SUBSCRIBE handler may invoke [upsert] mid-request while a NOTIFY
/// emitter on another zone is calling [getById] / [bumpCseq].
abstract interface class SubscriptionStore {
  Future<Subscription?> getById(SubscriptionId id);

  /// All non-terminated subscriptions watching [resourceAor]. Used by
  /// the NOTIFY emitter to fan out a state update.
  Future<List<Subscription>> listByResource(String resourceAor);

  /// Insert or replace [sub] under its [SubscriptionId]. Returns the
  /// stored record (==[sub] except for normalisation).
  Future<Subscription> upsert(Subscription sub);

  /// Allocate the next local-CSeq for outbound NOTIFY on [id]. Returns
  /// null if the subscription is gone.
  Future<int?> bumpCseq(SubscriptionId id);

  /// Drop terminated rows whose [Subscription.expiresAt] is older
  /// than [olderThan]. Implementations MAY no-op if they don't keep
  /// terminated rows around.
  Future<int> sweep(DateTime olderThan);

  /// Snapshot of every stored subscription (including terminated
  /// rows pending sweep). Used by the expiry watcher to walk for
  /// timed-out active subscriptions.
  Future<List<Subscription>> listAll();

  /// Sibling forks of a SUBSCRIBE — RFC 6665 §4.4.1. Returns every
  /// non-terminated subscription that shares [callId] + [fromTag] +
  /// [eventPackage] (and [eventId] when provided), regardless of
  /// to-tag. Used by a UAC/notifier to correlate the multiple
  /// dialogs a proxy may have created from a single SUBSCRIBE.
  Future<List<Subscription>> listForkSiblings({
    required String callId,
    required String fromTag,
    required String eventPackage,
    String? eventId,
  });
}

/// In-process store. Single-isolate; for multi-isolate fan-out plug a
/// shared backend (`sip_store` adapter in a later phase).
final class InMemorySubscriptionStore implements SubscriptionStore {
  InMemorySubscriptionStore();

  final Map<SubscriptionId, Subscription> _byId = {};

  @override
  Future<Subscription?> getById(SubscriptionId id) async => _byId[id];

  @override
  Future<List<Subscription>> listByResource(String resourceAor) async {
    final out = <Subscription>[];
    for (final s in _byId.values) {
      if (s.resourceAor == resourceAor &&
          s.state != SubscriptionStateKind.terminated) {
        out.add(s);
      }
    }
    return out;
  }

  @override
  Future<Subscription> upsert(Subscription sub) async {
    _byId[sub.id] = sub;
    return sub;
  }

  @override
  Future<int?> bumpCseq(SubscriptionId id) async {
    final existing = _byId[id];
    if (existing == null) return null;
    final next = existing.localCseq + 1;
    _byId[id] = existing.copyWith(localCseq: next);
    return next;
  }

  @override
  Future<int> sweep(DateTime olderThan) async {
    final drop = <SubscriptionId>[];
    for (final entry in _byId.entries) {
      if (entry.value.state == SubscriptionStateKind.terminated &&
          entry.value.expiresAt.isBefore(olderThan)) {
        drop.add(entry.key);
      }
    }
    for (final k in drop) {
      _byId.remove(k);
    }
    return drop.length;
  }

  @override
  Future<List<Subscription>> listAll() async => _byId.values.toList();

  @override
  Future<List<Subscription>> listForkSiblings({
    required String callId,
    required String fromTag,
    required String eventPackage,
    String? eventId,
  }) async {
    final out = <Subscription>[];
    for (final s in _byId.values) {
      final id = s.id;
      if (id.callId == callId &&
          id.fromTag == fromTag &&
          id.eventPackage == eventPackage &&
          id.eventId == eventId &&
          s.state != SubscriptionStateKind.terminated) {
        out.add(s);
      }
    }
    return out;
  }

  int get debugSize => _byId.length;
}
