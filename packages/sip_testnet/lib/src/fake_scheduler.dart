import 'dart:collection';

import 'package:sip_transaction/sip_transaction.dart';

/// Deterministic in-process scheduler. Pair with a [VirtualNetwork] (or
/// any code that takes a [Scheduler]) and drive virtual time forward
/// with [advance] / [drain].
///
/// Currently this is a near-verbatim copy of the fake used inside
/// `sip_transaction`'s own test/ tree. The duplication is intentional
/// for this slice — promoting it to a shared `sip_transaction.testing`
/// entry point is tracked as follow-up cleanup.
final class FakeScheduler implements Scheduler {
  Duration _now = Duration.zero;
  int _seq = 0;
  final List<_FakeTask> _tasks = <_FakeTask>[];

  Duration get now => _now;
  int get pendingCount => _tasks.where((t) => !t.cancelled).length;

  /// Pending tasks ordered by fire time (insertion seq as tiebreak).
  UnmodifiableListView<Duration> get pendingDelays {
    final live = _tasks.where((t) => !t.cancelled).toList()..sort(_compare);
    return UnmodifiableListView(live.map((t) => t.fireAt - _now).toList());
  }

  @override
  ScheduledTask schedule(Duration delay, void Function() callback) {
    final t = _FakeTask(_now + delay, _seq++, callback);
    _tasks.add(t);
    return t;
  }

  /// Advance virtual time by [delta]. Fires every task whose
  /// `fireAt <= now + delta`, including tasks scheduled during the
  /// advance itself.
  void advance(Duration delta) {
    final target = _now + delta;
    while (true) {
      _tasks.removeWhere((t) => t.cancelled);
      _tasks.sort(_compare);
      if (_tasks.isEmpty || _tasks.first.fireAt > target) break;
      final next = _tasks.removeAt(0);
      _now = next.fireAt;
      next.fire();
    }
    _now = target;
  }

  /// Fire every pending task regardless of fire time.
  void drain() {
    while (_tasks.any((t) => !t.cancelled)) {
      _tasks.removeWhere((t) => t.cancelled);
      _tasks.sort(_compare);
      final next = _tasks.removeAt(0);
      _now = next.fireAt;
      next.fire();
    }
  }

  static int _compare(_FakeTask a, _FakeTask b) {
    final c = a.fireAt.compareTo(b.fireAt);
    return c != 0 ? c : a.seq.compareTo(b.seq);
  }
}

final class _FakeTask implements ScheduledTask {
  _FakeTask(this.fireAt, this.seq, this.callback);

  final Duration fireAt;
  final int seq;
  final void Function() callback;
  var cancelled = false;

  void fire() {
    if (cancelled) return;
    callback();
  }

  @override
  void cancel() {
    cancelled = true;
  }

  @override
  bool get isCancelled => cancelled;
}
