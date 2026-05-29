import 'dart:math';

import 'package:sip_transaction/sip_transaction.dart';

import 'destination.dart';
import 'weighted_picker.dart';

/// Caches `Call-ID -> Destination` so all in-dialog requests of the
/// same dialog land on the same upstream. Entries are evicted after
/// [ttl] of inactivity; reads refresh the entry's deadline.
final class StickyDispatcher {
  StickyDispatcher({
    required WeightedPicker picker,
    required Clock clock,
    this.ttl = const Duration(minutes: 5),
  }) : _picker = picker,
       _clock = clock;

  final WeightedPicker _picker;
  final Clock _clock;
  final Duration ttl;
  final Map<String, _Entry> _bindings = <String, _Entry>{};

  /// Returns the destination bound to [callId], picking a fresh one
  /// (and caching it) on first sight. Returns `null` when no healthy
  /// destination is available.
  Destination? dispatch(String callId, Random rng) {
    _evict();
    final cached = _bindings[callId];
    final now = _clock.now();
    if (cached != null && cached.dest.healthy) {
      cached.deadline = now.add(ttl);
      return cached.dest;
    }
    final picked = _picker.pick(rng);
    if (picked == null) return null;
    _bindings[callId] = _Entry(picked, now.add(ttl));
    return picked;
  }

  /// Drop the binding for [callId] (e.g. on BYE).
  void forget(String callId) {
    _bindings.remove(callId);
  }

  int get size => _bindings.length;

  void _evict() {
    final now = _clock.now();
    _bindings.removeWhere((_, e) => !e.deadline.isAfter(now));
  }
}

final class _Entry {
  _Entry(this.dest, this.deadline);
  final Destination dest;
  DateTime deadline;
}
