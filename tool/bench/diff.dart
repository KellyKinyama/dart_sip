// Compare two benchmark result files and fail on regression.
//
// Usage:
//   dart run tool/bench/diff.dart BASELINE.json CURRENT.json [--threshold 0.10]
//
// Exit codes:
//   0 — every CURRENT bench is within `threshold` of BASELINE.
//   1 — at least one bench regressed by > threshold on `nsPerOp`.
//   2 — usage / parse error.
//
// A bench present only in CURRENT is treated as informational
// (printed, not failed). A bench present only in BASELINE is
// printed as REMOVED — not a failure, since deletions are
// intentional, but it makes drift visible.

import 'dart:convert';
import 'dart:io';

void main(List<String> args) {
  if (args.length < 2) {
    stderr.writeln(
      'usage: dart run tool/bench/diff.dart BASELINE CURRENT [--threshold 0.10]',
    );
    exit(2);
  }
  final baselinePath = args[0];
  final currentPath = args[1];
  var threshold = 0.10;
  for (var i = 2; i < args.length; i++) {
    if (args[i] == '--threshold' && i + 1 < args.length) {
      threshold = double.parse(args[++i]);
    }
  }

  final base = _load(baselinePath);
  final cur = _load(currentPath);

  var regressions = 0;
  final keys = {...base.keys, ...cur.keys}.toList()..sort();
  for (final k in keys) {
    final b = base[k];
    final c = cur[k];
    if (b == null) {
      stdout.writeln('  NEW       $k  -> ${_fmt(c!)}');
      continue;
    }
    if (c == null) {
      stdout.writeln('  REMOVED   $k  was ${_fmt(b)}');
      continue;
    }
    final delta = (c - b) / b;
    final pct = (delta * 100).toStringAsFixed(2);
    final tag = delta > threshold
        ? 'REGRESS'
        : delta < -threshold / 2
        ? 'IMPROVE'
        : 'ok     ';
    stdout.writeln('  $tag   $k  ${_fmt(b)} -> ${_fmt(c)}  ($pct%)');
    if (delta > threshold) regressions += 1;
  }

  if (regressions > 0) {
    stderr.writeln(
      '\n$regressions benchmark(s) regressed by more than '
      '${(threshold * 100).toStringAsFixed(0)}% on nsPerOp.',
    );
    exit(1);
  }
  stdout.writeln(
    '\nAll benchmarks within ${(threshold * 100).toStringAsFixed(0)}% of baseline.',
  );
}

Map<String, double> _load(String path) {
  final raw = jsonDecode(File(path).readAsStringSync()) as List;
  final out = <String, double>{};
  for (final entry in raw.cast<Map<String, Object?>>()) {
    final key = '${entry['package']}::${entry['name']}';
    out[key] = (entry['nsPerOp']! as num).toDouble();
  }
  return out;
}

String _fmt(double nsPerOp) {
  if (nsPerOp < 1000) return '${nsPerOp.toStringAsFixed(1)} ns/op';
  if (nsPerOp < 1e6) {
    return '${(nsPerOp / 1000).toStringAsFixed(2)} us/op';
  }
  return '${(nsPerOp / 1e6).toStringAsFixed(2)} ms/op';
}
