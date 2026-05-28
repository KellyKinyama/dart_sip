import 'dart:async';

/// Cancellable scheduled callback.
abstract interface class ScheduledTask {
  void cancel();
  bool get isCancelled;
}

/// Delayed-callback abstraction. The real implementation uses
/// `Timer`, but tests use `FakeScheduler` to advance virtual time
/// deterministically.
abstract interface class Scheduler {
  ScheduledTask schedule(Duration delay, void Function() callback);
}

final class SystemScheduler implements Scheduler {
  const SystemScheduler();

  @override
  ScheduledTask schedule(Duration delay, void Function() callback) {
    final timer = Timer(delay, callback);
    return _TimerTask(timer);
  }
}

final class _TimerTask implements ScheduledTask {
  _TimerTask(this._timer);
  final Timer _timer;
  var _cancelled = false;

  @override
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _timer.cancel();
  }

  @override
  bool get isCancelled => _cancelled || !_timer.isActive;
}
