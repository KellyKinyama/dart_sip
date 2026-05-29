import 'dart:async';

import 'pseudo_var.dart';

/// Mutable key/value bag of runtime configuration values exposed to
/// the routing layer through the `$cfg(NAME)` pseudo-variable.
///
/// Operators update entries with [set] / [remove]; live engines and
/// templates pick up changes on their next evaluation. Optional
/// [changes] stream notifies external watchers (e.g. for metrics).
final class ConfigBag {
  ConfigBag([Map<String, String>? initial])
    : _values = Map<String, String>.from(initial ?? const {});

  final Map<String, String> _values;
  final StreamController<ConfigChange> _changes =
      StreamController<ConfigChange>.broadcast();

  /// Current value for [name], or `null` if unset.
  String? operator [](String name) => _values[name];

  /// Update / insert [name].
  void set(String name, String value) {
    final old = _values[name];
    if (old == value) return;
    _values[name] = value;
    _changes.add(ConfigChange(name: name, previous: old, current: value));
  }

  /// Remove [name]; no-op if not present.
  void remove(String name) {
    if (!_values.containsKey(name)) return;
    final old = _values.remove(name);
    _changes.add(ConfigChange(name: name, previous: old, current: null));
  }

  /// Returns an immutable snapshot of current entries.
  Map<String, String> snapshot() => Map<String, String>.unmodifiable(_values);

  /// Stream of every successful change.
  Stream<ConfigChange> get changes => _changes.stream;

  /// Drop-in `extraResolvers` map for [Engine] (and [Template.expand]).
  /// Registers `$cfg(NAME)` so templates can reference any current
  /// value; missing names resolve to `null` (renders as empty string
  /// in [Template]).
  Map<String, PseudoVarResolver> get engineExtraResolvers => {
    'cfg': (ctx, arg) => arg == null ? null : _values[arg],
  };

  /// Names to add to `RouteScript.parse(extraVarNames: ...)` so the
  /// script can mention `$cfg(...)` without an "unknown pseudo-var"
  /// parse error.
  static const Set<String> scriptExtraVarNames = {'cfg'};

  Future<void> close() async {
    if (_changes.isClosed) return;
    await _changes.close();
  }
}

/// A change emitted by [ConfigBag.changes].
final class ConfigChange {
  const ConfigChange({
    required this.name,
    required this.previous,
    required this.current,
  });
  final String name;
  final String? previous;
  final String? current;
  @override
  String toString() =>
      'ConfigChange($name: ${previous ?? "(unset)"} -> ${current ?? "(unset)"})';
}
