// Tiny inline benchmark harness. Each `*_bench.dart` defines one or
// more named benchmarks via `Bench.run` and prints a single JSON
// document to stdout (kept on one line so the runner can parse it
// per-process without interleaving issues).
//
// The shape of one benchmark result:
//   {
//     "package": "sip_core",
//     "name": "SipParser.parse INVITE",
//     "iterations": 10000,
//     "elapsedMicros": 41234,
//     "nsPerOp": 4123.4,
//     "opsPerSecond": 242538.5
//   }
//
// The runner (`tool/bench/run_all.dart`) collects an array of these
// across all packages and writes them to `benchmark-results.json`.
// The diff tool (`tool/bench/diff.dart`) compares two such files
// and exits non-zero on any > 10 % regression in `nsPerOp`.

import 'dart:convert';

typedef BenchBody = void Function();

class Bench {
  Bench._();

  /// Time [body] across [iterations] calls after a warm-up phase of
  /// [warmup] calls. Records the result under [name] / [package] in
  /// the global collector and prints the cumulative JSON document on
  /// every call so the runner can read a stable snapshot at process
  /// exit (last write wins).
  static void run(
    String package,
    String name,
    BenchBody body, {
    int iterations = 10000,
    int warmup = 1000,
  }) {
    for (var i = 0; i < warmup; i++) {
      body();
    }
    final sw = Stopwatch()..start();
    for (var i = 0; i < iterations; i++) {
      body();
    }
    sw.stop();
    final elapsedMicros = sw.elapsedMicroseconds;
    final nsPerOp = elapsedMicros * 1000 / iterations;
    final opsPerSecond = iterations * 1e6 / elapsedMicros;
    _results.add(<String, Object>{
      'package': package,
      'name': name,
      'iterations': iterations,
      'elapsedMicros': elapsedMicros,
      'nsPerOp': nsPerOp,
      'opsPerSecond': opsPerSecond,
    });
    _emit();
  }

  static final List<Map<String, Object>> _results = [];

  static void _emit() {
    // Single-line JSON so the runner reads exactly one document.
    final encoded = jsonEncode(_results);
    // ignore: avoid_print
    print(encoded);
  }
}
