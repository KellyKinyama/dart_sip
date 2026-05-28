import 'dart:async';
import 'dart:typed_data';

import 'package:sip_transport/sip_transport.dart';

import 'scheduler.dart';
import 'transaction.dart';
import 'transaction_key.dart';

/// Shared internal plumbing for the four FSMs. Package-private.
abstract base class TxBase implements Transaction {
  TxBase({
    required TransactionKey key,
    required Endpoint remote,
    required this.scheduler,
    required this.send,
    void Function(Transaction)? onTerminated,
  }) : _key = key,
       _remote = remote,
       _onTerminated = onTerminated;

  final TransactionKey _key;
  final Endpoint _remote;
  final Scheduler scheduler;
  final TransactionSend send;
  final void Function(Transaction)? _onTerminated;

  // Sync broadcast: listeners receive events on the same stack frame as
  // `emit`. The FSMs are themselves synchronous, so this keeps test
  // assertions simple and avoids needless microtask scheduling on the
  // hot path. Listeners must not call back into the transaction (they
  // never need to).
  final StreamController<TransactionEvent> _events =
      StreamController<TransactionEvent>.broadcast(sync: true);
  final List<ScheduledTask> _timers = <ScheduledTask>[];

  TransactionState protectedState = TransactionState.terminated;

  @override
  TransactionKey get key => _key;

  @override
  Endpoint get remote => _remote;

  @override
  TransactionState get state => protectedState;

  @override
  Stream<TransactionEvent> get events => _events.stream;

  @override
  bool get isTerminated => protectedState == TransactionState.terminated;

  /// Emit a TU event. Silently dropped after termination.
  void emit(TransactionEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  /// Schedule a timer that auto-removes itself from the active list
  /// when it fires (or is cancelled). Caller still must check
  /// `state` inside the callback to avoid acting on a stale tx.
  ScheduledTask arm(Duration delay, void Function() callback) {
    late ScheduledTask task;
    task = scheduler.schedule(delay, () {
      _timers.remove(task);
      callback();
    });
    _timers.add(task);
    return task;
  }

  /// Try to transmit on the wire; swallow + report send failures so
  /// the FSM can react via [TransportFailureEvent].
  void trySend(Uint8List bytes, Endpoint dest) {
    try {
      send(bytes, dest);
    } catch (e) {
      emit(TransportFailureEvent(this, e));
    }
  }

  @override
  void terminate() {
    if (protectedState == TransactionState.terminated) return;
    protectedState = TransactionState.terminated;
    for (final t in _timers) {
      t.cancel();
    }
    _timers.clear();
    emit(TransactionTerminatedEvent(this));
    _onTerminated?.call(this);
    // Close the controller on a microtask so listeners observing the
    // terminated event still see it before the stream closes.
    scheduleMicrotask(() {
      if (!_events.isClosed) _events.close();
    });
  }
}
