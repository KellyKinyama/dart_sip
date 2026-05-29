/// Long-running deterministic fuzz driver (ROADMAP T4).
///
/// Usage from `packages/sip_core/`:
///
///   dart run tool/fuzz.dart --minutes 30
///   dart run tool/fuzz.dart --iterations 1000000
///   dart run tool/fuzz.dart --seed 0xC0FFEE --minutes 5
///   dart run tool/fuzz.dart --corpus test/fuzz_corpus --minutes 1
///
/// Contract: every input must EITHER parse to a [SipMessage] OR throw
/// a [SipParseError]. Any other thrown object is a parser bug; the
/// offending input bytes are persisted under `--corpus` so the failure
/// becomes a permanent regression test (see
/// `test/fuzz_corpus_regression_test.dart`).
///
/// Inputs are drawn from a weighted mix of structure-aware mutators
/// (header-grammar and SDP-grammar) plus pure random bytes, so we
/// stress the parser at multiple grammar levels.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';

import 'structured_mutators.dart';

const _parser = SipParser();

void main(List<String> argv) async {
  final args = _Args.parse(argv);
  stdout.writeln('dart_sip fuzz driver');
  stdout.writeln('  seed       : 0x${args.seed.toRadixString(16)}');
  stdout.writeln('  budget     : ${args.budgetDescription}');
  stdout.writeln('  corpus dir : ${args.corpusDir.path}');
  stdout.writeln(
    '  mutators   : ${structuredMutators.length} structured + 1 random',
  );
  stdout.writeln('');

  if (!args.corpusDir.existsSync()) {
    args.corpusDir.createSync(recursive: true);
  }

  final state = _RunState(start: DateTime.now(), totalBudget: args.budget);
  const reportEvery = Duration(seconds: 5);
  var nextReport = state.start.add(reportEvery);

  // Allow Ctrl-C to print a final summary.
  StreamSubscription<ProcessSignal>? sigintSub;
  var stopRequested = false;
  try {
    sigintSub = ProcessSignal.sigint.watch().listen((_) {
      stopRequested = true;
    });
  } catch (_) {
    // sigint not supported on this platform; ignore.
  }

  for (var i = 0; ; i++) {
    if (stopRequested) break;
    if (args.budget is _BudgetIterations) {
      if (i >= (args.budget as _BudgetIterations).count) break;
    } else if (args.budget is _BudgetMinutes) {
      final elapsed = DateTime.now().difference(state.start);
      if (elapsed.inSeconds >= (args.budget as _BudgetMinutes).minutes * 60) {
        break;
      }
    }

    final iterRng = Random(args.seed ^ i);
    // 1 in 10 iterations: pure random bytes (legacy mutator family).
    final useRandom = iterRng.nextInt(10) == 0;
    final String mutatorName;
    final Uint8List input;
    if (useRandom) {
      mutatorName = 'random.bytes';
      final len = iterRng.nextInt(2048);
      final bytes = Uint8List(len);
      for (var j = 0; j < len; j++) {
        bytes[j] = iterRng.nextInt(256);
      }
      input = bytes;
    } else {
      final m = structuredMutators[iterRng.nextInt(structuredMutators.length)];
      mutatorName = m.name;
      input = m.fn(iterRng);
    }

    try {
      _parser.parse(input);
      state.parsedOk++;
    } on SipParseError {
      state.parseErr++;
    } catch (e, st) {
      state.crashes++;
      _saveCrash(args.corpusDir, input, mutatorName, args.seed, i, e, st);
      stdout.writeln(
        '\n[CRASH] iter=$i mutator=$mutatorName seed=0x${args.seed.toRadixString(16)} '
        'kind=${e.runtimeType} msg=$e',
      );
    }

    state.total++;

    final now = DateTime.now();
    if (now.isAfter(nextReport)) {
      _printProgress(state, now);
      nextReport = now.add(reportEvery);
    }
  }

  await sigintSub?.cancel();
  _printProgress(state, DateTime.now());
  stdout.writeln('');
  stdout.writeln(
    'done. total=${state.total} ok=${state.parsedOk} '
    'parseErr=${state.parseErr} crashes=${state.crashes}',
  );
  if (state.crashes > 0) {
    stdout.writeln('crash corpus dir: ${args.corpusDir.path}');
    exitCode = 1;
  }
}

void _printProgress(_RunState s, DateTime now) {
  final elapsed = now.difference(s.start);
  final secs = elapsed.inMilliseconds / 1000.0;
  final rate = secs > 0 ? (s.total / secs).toStringAsFixed(0) : 'n/a';
  stdout.write(
    '\r[${_fmtDuration(elapsed)}] iter=${s.total} '
    'ok=${s.parsedOk} parseErr=${s.parseErr} '
    'crashes=${s.crashes} rate=$rate/s   ',
  );
}

String _fmtDuration(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return '${h.toString().padLeft(2, '0')}:$m:$s';
}

void _saveCrash(
  Directory dir,
  Uint8List input,
  String mutator,
  int seed,
  int iter,
  Object err,
  StackTrace st,
) {
  final tag = _shortHash(input);
  final base = '${dir.path}/crash_$tag';
  File('$base.sip').writeAsBytesSync(input);
  final sidecar = StringBuffer()
    ..writeln('mutator: $mutator')
    ..writeln('seed   : 0x${seed.toRadixString(16)}')
    ..writeln('iter   : $iter')
    ..writeln('kind   : ${err.runtimeType}')
    ..writeln('msg    : $err')
    ..writeln('--- stack ---')
    ..writeln(st.toString());
  File('$base.txt').writeAsStringSync(sidecar.toString());
}

String _shortHash(Uint8List bytes) {
  // FNV-1a 64-bit, then hex (16 chars). Avoids pulling in package:crypto.
  var hash = 0xcbf29ce484222325;
  const prime = 0x100000001b3;
  const mask = 0xFFFFFFFFFFFFFFFF;
  for (final b in bytes) {
    hash ^= b;
    hash = (hash * prime) & mask;
  }
  return hash.toRadixString(16).padLeft(16, '0');
}

class _RunState {
  _RunState({required this.start, required this.totalBudget});
  final DateTime start;
  final _Budget totalBudget;
  int total = 0;
  int parsedOk = 0;
  int parseErr = 0;
  int crashes = 0;
}

sealed class _Budget {
  const _Budget();
}

class _BudgetMinutes extends _Budget {
  const _BudgetMinutes(this.minutes);
  final int minutes;
}

class _BudgetIterations extends _Budget {
  const _BudgetIterations(this.count);
  final int count;
}

class _Args {
  _Args({required this.seed, required this.budget, required this.corpusDir});
  final int seed;
  final _Budget budget;
  final Directory corpusDir;

  String get budgetDescription => switch (budget) {
    _BudgetMinutes(:final minutes) => '$minutes minute(s)',
    _BudgetIterations(:final count) => '$count iterations',
  };

  static _Args parse(List<String> argv) {
    int seed = 0x5151BABE;
    _Budget? budget;
    Directory corpus = Directory('test/fuzz_corpus');
    for (var i = 0; i < argv.length; i++) {
      final a = argv[i];
      String? next() {
        if (i + 1 >= argv.length) {
          _die('missing value for $a');
        }
        return argv[++i];
      }

      switch (a) {
        case '--seed':
          seed = _parseInt(next()!);
        case '--minutes':
          budget = _BudgetMinutes(int.parse(next()!));
        case '--iterations':
          budget = _BudgetIterations(int.parse(next()!));
        case '--corpus':
          corpus = Directory(next()!);
        case '-h' || '--help':
          _printHelp();
          exit(0);
        default:
          _die('unknown arg: $a');
      }
    }
    budget ??= const _BudgetMinutes(1);
    return _Args(seed: seed, budget: budget, corpusDir: corpus);
  }

  static int _parseInt(String s) {
    if (s.startsWith('0x') || s.startsWith('0X')) {
      return int.parse(s.substring(2), radix: 16);
    }
    return int.parse(s);
  }

  static Never _die(String msg) {
    stderr.writeln('error: $msg');
    _printHelp();
    exit(2);
  }

  static void _printHelp() {
    stderr.writeln(
      'usage: dart run tool/fuzz.dart '
      '[--seed N] [--minutes N | --iterations N] [--corpus DIR]',
    );
  }
}
