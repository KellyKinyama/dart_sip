// Workspace benchmark runner.
//
// Discovers `packages/*/benchmark/*_bench.dart`, runs each in its
// own `dart` process (so allocation budgets don't bleed across
// benches), parses the JSON document each one prints on its last
// line, concatenates everything into a single array, and writes it
// to `benchmark-results.json` at the workspace root.
//
// Usage: `dart run tool/bench/run_all.dart [--output FILE]`.
//
// Exit code is non-zero only on infrastructure failure (a benchmark
// process crashed, output unparseable). Per-bench perf decisions
// are made by `tool/bench/diff.dart`.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

Future<void> main(List<String> args) async {
  var outputPath = 'benchmark-results.json';
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--output' && i + 1 < args.length) {
      outputPath = args[++i];
    }
  }

  final benches = _discover(Directory('packages'));
  if (benches.isEmpty) {
    stderr.writeln('No benchmark files found under packages/*/benchmark/');
    exit(2);
  }

  final all = <Map<String, Object?>>[];
  for (final f in benches) {
    final relPath = 'benchmark/${_basename(f.path)}';
    final pkgDir = _normalize(f.parent.parent.absolute.path);
    stdout.writeln(
      '[bench] running ${f.parent.parent.uri.pathSegments.lastWhere((s) => s.isNotEmpty)}/$relPath',
    );
    final r = await Process.run(
      Platform.resolvedExecutable,
      ['run', relPath],
      workingDirectory: pkgDir,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (r.exitCode != 0) {
      stderr.writeln('[bench] FAILED $pkgDir/$relPath: exit ${r.exitCode}');
      stderr.writeln(r.stdout);
      stderr.writeln(r.stderr);
      exit(r.exitCode);
    }
    final lastJsonLine = (r.stdout as String)
        .split('\n')
        .map((l) => l.trim())
        .lastWhere((l) => l.startsWith('['), orElse: () => '');
    if (lastJsonLine.isEmpty) {
      stderr.writeln('[bench] no JSON output from $pkgDir/$relPath (skipped)');
      continue;
    }
    final results = (jsonDecode(lastJsonLine) as List)
        .cast<Map<String, Object?>>();
    all.addAll(results);
  }

  const encoder = JsonEncoder.withIndent('  ');
  File(outputPath).writeAsStringSync('${encoder.convert(all)}\n');
  stdout.writeln('[bench] ${all.length} results -> $outputPath');
}

String _basename(String p) {
  final i = p.lastIndexOf(RegExp(r'[\\/]'));
  return i < 0 ? p : p.substring(i + 1);
}

String _normalize(String p) => Platform.isWindows ? p.replaceAll('/', '\\') : p;

List<File> _discover(Directory root) {
  final out = <File>[];
  if (!root.existsSync()) return out;
  for (final pkg in root.listSync().whereType<Directory>()) {
    final benchDir = Directory('${pkg.path}/benchmark');
    if (!benchDir.existsSync()) continue;
    for (final f in benchDir.listSync().whereType<File>()) {
      if (f.path.endsWith('_bench.dart')) out.add(f);
    }
  }
  out.sort((a, b) => a.path.compareTo(b.path));
  return out;
}
