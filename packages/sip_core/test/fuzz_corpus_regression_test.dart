/// Crash-corpus regression test (ROADMAP T4).
///
/// Every byte sequence persisted under `test/fuzz_corpus/` by
/// `tool/fuzz.dart` becomes a permanent regression case. Each
/// `*.sip` file in that directory is fed through [SipParser.parse]
/// and must either succeed or throw [SipParseError] — never any
/// other exception.
///
/// The directory may be empty in a green tree; that is allowed
/// (the test reports "no crash corpus yet" and passes).
@Tags(['fuzz'])
library;

import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:test/test.dart';

const _parser = SipParser();

void main() {
  final dir = Directory('test/fuzz_corpus');
  final files = dir.existsSync()
      ? (dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.sip'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path)))
      : <File>[];

  group('fuzz corpus regression', () {
    if (files.isEmpty) {
      test('corpus is empty (no recorded crashes)', () {
        expect(true, isTrue);
      });
      return;
    }
    for (final f in files) {
      final name = f.uri.pathSegments.last;
      test(name, () {
        final bytes = f.readAsBytesSync();
        try {
          _parser.parse(bytes);
        } on SipParseError {
          // accepted contract
        } catch (e, st) {
          fail(
            'corpus input $name still crashes parser with '
            '${e.runtimeType}: $e\n$st',
          );
        }
      });
    }
  });
}
