import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';

import 'engine.dart';
import 'engine_holder.dart';
import 'script.dart';

/// Watches a routing-script file and atomically swaps the engine in
/// [holder] every time the source changes and re-parses successfully.
///
/// If a reload fails (I/O error or [ScriptError]), the previous engine
/// stays in force and the failure is published on [errors].
final class ScriptHotLoader {
  ScriptHotLoader._({
    required this.holder,
    required this.path,
    required this.extraVarNames,
    required Duration debounce,
    StreamSubscription<FileSystemEvent>? watchSub,
  }) : _watchSub = watchSub,
       _debounce = debounce;

  /// Open [path], parse it into an [Engine] and start watching the
  /// file for changes. Throws on the first parse (or I/O failure) so
  /// callers can surface a startup-time config error.
  static Future<ScriptHotLoader> watch(
    String path, {
    Set<String> extraVarNames = const {},
    Duration debounce = const Duration(milliseconds: 50),
  }) async {
    final src = await File(path).readAsString();
    final initial = Engine(
      RouteScript.parse(src, extraVarNames: extraVarNames),
    );
    final holder = EngineHolder(initial);

    final loader = ScriptHotLoader._(
      holder: holder,
      path: path,
      extraVarNames: extraVarNames,
      debounce: debounce,
    );

    // Watch the parent directory (single-file watch is unreliable on
    // some platforms, notably Windows when the file is replaced via
    // an atomic rename).
    final dir = Directory(File(path).parent.absolute.path);
    if (dir.existsSync()) {
      final sub = dir.watch(events: FileSystemEvent.all).listen((event) {
        if (event.path == File(path).absolute.path ||
            event.path.endsWith(File(path).uri.pathSegments.last)) {
          loader._scheduleReload();
        }
      });
      loader._watchSub = sub;
    }
    return loader;
  }

  /// Construct a loader without filesystem watching (useful for tests
  /// and in-memory scenarios). [reloadNow] still works and reads from
  /// disk on demand.
  static Future<ScriptHotLoader> manual(
    String path, {
    Set<String> extraVarNames = const {},
  }) async {
    final src = await File(path).readAsString();
    final initial = Engine(
      RouteScript.parse(src, extraVarNames: extraVarNames),
    );
    return ScriptHotLoader._(
      holder: EngineHolder(initial),
      path: path,
      extraVarNames: extraVarNames,
      debounce: Duration.zero,
    );
  }

  final EngineHolder holder;
  final String path;
  final Set<String> extraVarNames;
  final Duration _debounce;
  StreamSubscription<FileSystemEvent>? _watchSub;
  Timer? _debounceTimer;
  final StreamController<ReloadError> _errors =
      StreamController<ReloadError>.broadcast();
  bool _closed = false;

  /// Errors observed during reload attempts. The previous engine
  /// stays in force on failure.
  Stream<ReloadError> get errors => _errors.stream;

  void _scheduleReload() {
    if (_closed) return;
    _debounceTimer?.cancel();
    if (_debounce == Duration.zero) {
      unawaited(reloadNow());
      return;
    }
    _debounceTimer = Timer(_debounce, () {
      unawaited(reloadNow());
    });
  }

  /// Re-read and re-parse [path] immediately. On success, the engine
  /// is swapped via [holder]; on failure, [errors] is notified and
  /// the current engine is left untouched.
  Future<void> reloadNow() async {
    if (_closed) return;
    try {
      final src = await File(path).readAsString();
      final next = Engine(RouteScript.parse(src, extraVarNames: extraVarNames));
      holder.replace(next);
    } on Object catch (e, st) {
      if (!_errors.isClosed) {
        _errors.add(ReloadError(e, st, DateTime.now()));
      }
    }
  }

  /// Cancel filesystem watching and close streams.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _debounceTimer?.cancel();
    await _watchSub?.cancel();
    await holder.close();
    if (!_errors.isClosed) await _errors.close();
  }
}

@immutable
final class ReloadError {
  const ReloadError(this.error, this.stackTrace, this.at);
  final Object error;
  final StackTrace stackTrace;
  final DateTime at;
  @override
  String toString() => 'ReloadError($at): $error';
}
