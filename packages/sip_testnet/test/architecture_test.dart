/// Architecture rules — enforced as tests so violations fail CI loudly
/// instead of slowly rotting the layering.
///
/// Each rule scans the workspace via `dart:io` (allowed in TEST code)
/// and asserts a property over file contents. Rules are listed under
/// names so failure messages point at the rule, not the matcher.
library;

import 'dart:io';

import 'package:test/test.dart';

/// Workspace packages dir (resolved relative to this test file).
Directory get _packagesDir {
  // `dart test` runs with cwd = package root, so packages/ is one up.
  final cwd = Directory.current;
  final candidate = cwd.parent;
  if (Directory('${candidate.path}/sip_core').existsSync()) return candidate;
  throw StateError('cannot locate workspace packages/ from cwd=${cwd.path}');
}

List<File> _libDartFiles(String pkg) {
  final dir = Directory('${_packagesDir.path}/$pkg/lib');
  if (!dir.existsSync()) return const <File>[];
  return dir
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      .toList();
}

List<File> _testDartFiles(String pkg) {
  final dir = Directory('${_packagesDir.path}/$pkg/test');
  if (!dir.existsSync()) return const <File>[];
  return dir
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      .toList();
}

List<String> _allPackages() {
  return _packagesDir
      .listSync()
      .whereType<Directory>()
      .map((d) => d.uri.pathSegments.where((s) => s.isNotEmpty).last)
      .where((n) => n.startsWith('sip_'))
      .toList()
    ..sort();
}

/// Find files in [files] whose contents match [pattern] (multiline,
/// case-sensitive). Returns workspace-relative paths.
List<String> _hits(List<File> files, RegExp pattern) {
  final out = <String>[];
  final rootPrefix = _packagesDir.path.replaceAll('\\', '/');
  for (final f in files) {
    final text = f.readAsStringSync();
    if (pattern.hasMatch(text)) {
      final rel = f.path.replaceAll('\\', '/').replaceFirst('$rootPrefix/', '');
      out.add(rel);
    }
  }
  return out;
}

void main() {
  group('architecture rules', () {
    test('R1: sip_core must not import dart:io', () {
      final hits = _hits(
        _libDartFiles('sip_core'),
        RegExp(r'''import\s+['"]dart:io['"]'''),
      );
      expect(
        hits,
        isEmpty,
        reason:
            'sip_core is the layer-zero data/parsing package and must '
            'run on web/wasm. Move InternetAddress/Socket usage to '
            'sip_transport.',
      );
    });

    test('R2: sip_core must not use Timer/Stopwatch (timing belongs to '
        'sip_transaction)', () {
      final hits = _hits(
        _libDartFiles('sip_core'),
        RegExp(r'\b(Stopwatch\(|Timer\.periodic|Timer\()'),
      );
      expect(
        hits,
        isEmpty,
        reason:
            'sip_core must be timing-free; schedule via Scheduler from '
            'sip_transaction.',
      );
    });

    test('R3: sip_core must not depend on any other sip_* package', () {
      final hits = _hits(
        _libDartFiles('sip_core'),
        RegExp(r'''import\s+['"]package:sip_(?!core/)\w+'''),
      );
      expect(
        hits,
        isEmpty,
        reason:
            'sip_core is at the bottom of the dependency DAG; every '
            'other package may import IT, not the other way around.',
      );
    });

    test('R4: no `print(` in any lib/** (use a logger or event stream)', () {
      final offenders = <String>[];
      for (final pkg in _allPackages()) {
        offenders.addAll(_hits(_libDartFiles(pkg), RegExp(r'(?<!\w)print\(')));
      }
      expect(
        offenders,
        isEmpty,
        reason:
            'Production lib/ code must not call print(). Emit a typed '
            'event or use package:logging instead.',
      );
    });

    test('R5: no cross-package relative imports in lib/** (use package: '
        'URIs)', () {
      final offenders = <String>[];
      for (final pkg in _allPackages()) {
        offenders.addAll(
          _hits(
            _libDartFiles(pkg),
            // `../` is fine within a package; `../../` always escapes
            // a package's lib/ root and is the smoking gun.
            RegExp(r'''import\s+['"]\.\./\.\./'''),
          ),
        );
      }
      expect(
        offenders,
        isEmpty,
        reason:
            'Cross-package coupling must go through `package:sip_*` '
            'URIs declared in pubspec.yaml, never through `../../` '
            'directory escapes.',
      );
    });

    test("R6: tests must not reach into ANOTHER package's src/", () {
      final pkgs = _allPackages();
      final offenders = <String>[];
      for (final pkg in pkgs) {
        // Pattern: package:sip_<other>/src/...   where <other> != pkg
        final otherSrc = RegExp(r'''import\s+['"]package:(sip_\w+)/src/''');
        for (final f in _testDartFiles(pkg)) {
          final text = f.readAsStringSync();
          for (final m in otherSrc.allMatches(text)) {
            final referenced = m.group(1)!;
            if (referenced != pkg) {
              offenders.add(
                '${f.path.replaceAll("\\", "/")}: imports $referenced/src/',
              );
            }
          }
        }
      }
      expect(
        offenders,
        isEmpty,
        reason:
            'A test may only reach into its own package\'s src/. To '
            'expose internals to other packages, add an explicit '
            'export from that package\'s public library.',
      );
    });

    test('R7: every sip_* package has a pubspec.yaml and a public '
        'library file', () {
      final missing = <String>[];
      for (final pkg in _allPackages()) {
        final pub = File('${_packagesDir.path}/$pkg/pubspec.yaml');
        final lib = File('${_packagesDir.path}/$pkg/lib/$pkg.dart');
        if (!pub.existsSync()) missing.add('$pkg/pubspec.yaml');
        if (!lib.existsSync()) missing.add('$pkg/lib/$pkg.dart');
      }
      expect(
        missing,
        isEmpty,
        reason:
            'Every package needs a pubspec and a top-level library file '
            'matching its directory name.',
      );
    });

    // R8 and R9 are ratchet rules: a curated allowlist of files that
    // currently bypass injected clock / scheduler primitives. The set
    // can only shrink — adding new offenders requires editing this
    // file in the same PR, which makes the policy visible at review
    // time. Removing an allowlist entry whose hit no longer exists
    // also fails the test, so the list cannot rot.

    test('R8: no raw `DateTime.now()` in lib/** outside the allowlist', () {
      _ratchet(
        pattern: RegExp(r'\bDateTime\.now\('),
        allowlist: _dateTimeNowAllowlist,
        ruleName: 'R8',
        ruleHint:
            'Wall-clock access in business logic must go through an '
            'injected `Clock` (see sip_transaction/clock.dart) so '
            'tests can advance time deterministically.',
      );
    });

    test('R9: no raw `Timer(` / `Timer.periodic(` in lib/** outside the '
        'allowlist', () {
      _ratchet(
        pattern: RegExp(r'\bTimer(\.periodic)?\('),
        allowlist: _timerAllowlist,
        ruleName: 'R9',
        ruleHint:
            'Scheduling in business logic must go through the '
            '`Scheduler` injected from sip_transaction so tests can '
            'fire timers synchronously without real wall-clock waits.',
      );
    });

    test('discovery: workspace contains the expected 19 packages', () {
      // This test is informational — if it fails, update the count
      // along with the new package addition.
      expect(_allPackages().length, 19, reason: _allPackages().join(', '));
    });
  });
}

/// Files allowed to call `DateTime.now()` directly. Most are boundary
/// adapters (sockets stamping arrival time, journal compaction picking
/// a temp-file suffix) or the `Clock` implementation itself.
const _dateTimeNowAllowlist = <String>{
  'sip_obs/lib/src/hep3.dart',
  'sip_route/lib/src/engine_holder.dart',
  'sip_route/lib/src/script_hot_loader.dart',
  'sip_store/lib/src/journaled_store.dart',
  'sip_testnet/lib/src/transport.dart',
  'sip_transaction/lib/src/clock.dart',
  'sip_transport/lib/src/cert_watcher.dart',
  'sip_transport/lib/src/stream_transport_base.dart',
  'sip_transport/lib/src/transport.dart',
  'sip_transport/lib/src/udp_transport.dart',
  'sip_transport/lib/src/websocket_transport_base.dart',
};

/// Files allowed to construct `Timer` / `Timer.periodic` directly.
/// Almost always either the scheduler itself, or a transport that
/// has to talk to a real socket and so owns its own keep-alive /
/// idle-timeout timers.
const _timerAllowlist = <String>{
  'sip_route/lib/src/script_hot_loader.dart',
  'sip_store/lib/src/in_memory_store.dart',
  'sip_transaction/lib/src/scheduler.dart',
  'sip_transport/lib/src/cert_watcher.dart',
  'sip_transport/lib/src/stream_transport_base.dart',
  'sip_uac/lib/src/keep_alive_pinger.dart',
};

void _ratchet({
  required RegExp pattern,
  required Set<String> allowlist,
  required String ruleName,
  required String ruleHint,
}) {
  final hits = <String>{};
  for (final pkg in _allPackages()) {
    for (final rel in _hits(_libDartFiles(pkg), pattern)) {
      hits.add(rel);
    }
  }
  final newOffenders = hits.difference(allowlist).toList()..sort();
  final staleEntries = allowlist.difference(hits).toList()..sort();
  expect(
    newOffenders,
    isEmpty,
    reason:
        '$ruleName: new files match `${pattern.pattern}` but are not '
        'in the allowlist. $ruleHint If this introduction is '
        'intentional, add the path to architecture_test.dart in the '
        'same PR so reviewers see the policy waiver.',
  );
  expect(
    staleEntries,
    isEmpty,
    reason:
        '$ruleName allowlist contains files that no longer match '
        '`${pattern.pattern}`. Remove them from architecture_test.dart '
        'so the allowlist cannot rot.',
  );
}
