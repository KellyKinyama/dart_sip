import 'dart:collection';

import 'package:sip_transaction/sip_transaction.dart';

/// Deterministic scheduler for unit tests. Advance virtual time with
/// [advance]; tasks scheduled relative to current virtual time fire in
/// strict order. Recursively schedules tasks fire correctly because we
/// re-pick the next due task after each callback.
final class FakeScheduler implements Scheduler {
  Duration _now = Duration.zero;
  int _seq = 0;
  final List<_FakeTask> _tasks = <_FakeTask>[];

  Duration get now => _now;
  int get pendingCount => _tasks.where((t) => !t.cancelled).length;

  /// Pending tasks ordered by fire time (and insertion seq as tiebreak).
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

  /// Advance virtual time by [delta]. Fires all due callbacks (including
  /// any scheduled during this advance, as long as they're <= target).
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

  /// Fire all currently-pending tasks regardless of their fire time.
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
