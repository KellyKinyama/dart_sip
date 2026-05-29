import 'dart:async';

import 'package:meta/meta.dart';

import 'engine.dart';

/// A function that yields the [Engine] currently in force. Used by
/// adapters (e.g. `sip_proxy.RoutedRouter`) to pick up hot-swapped
/// rule sets without re-construction.
typedef EngineProvider = Engine Function();

/// Holds a mutable reference to the current [Engine]. The reference
/// can be swapped atomically — any consumer that resolves the engine
/// through [current] (or via the [provider]) sees the new instance on
/// its next read.
final class EngineHolder {
  EngineHolder(Engine initial) : _current = initial;

  Engine _current;

  /// The engine currently in force.
  Engine get current => _current;

  /// A closure that always returns the latest engine, suitable to
  /// pass to adapters expecting an [EngineProvider].
  EngineProvider get provider =>
      () => _current;

  final StreamController<EngineSwap> _swaps =
      StreamController<EngineSwap>.broadcast();

  /// Broadcasts every successful [replace] call.
  Stream<EngineSwap> get onSwap => _swaps.stream;

  /// Swap the engine atomically. The replacement is published on
  /// [onSwap] after [current] has been updated, so listeners that
  /// re-read [current] in response always observe the new engine.
  void replace(Engine next) {
    final previous = _current;
    _current = next;
    _swaps.add(
      EngineSwap(previous: previous, current: next, at: DateTime.now()),
    );
  }

  /// Close the [onSwap] stream. Idempotent.
  Future<void> close() async {
    if (_swaps.isClosed) return;
    await _swaps.close();
  }
}

/// Event emitted by [EngineHolder.onSwap].
@immutable
final class EngineSwap {
  const EngineSwap({
    required this.previous,
    required this.current,
    required this.at,
  });
  final Engine previous;
  final Engine current;
  final DateTime at;
}
