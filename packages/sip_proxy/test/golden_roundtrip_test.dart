/// Golden-corpus round-trip stability test (ROADMAP T2).
///
/// For every `.sip` fixture under `test/golden/` we assert:
///
///   parse(bytes) succeeds, and
///   parse(serialize(parse(bytes))) is structurally equal to parse(bytes).
///
/// We do NOT require byte equality: [SipWireBuilder] is free to normalise
/// header casing / spacing. We do require that re-serialising and
/// re-parsing yields the same message *shape* — same start line, same
/// ordered (name, trimmed-value) header list, same body bytes.
///
/// Adding a golden: drop a new file under `test/golden/` with `\n` or
/// `\r\n` line endings (the loader normalises to CRLF). The test
/// auto-discovers every `*.sip` in that directory.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/src/wire_builder.dart';
import 'package:test/test.dart';

const _parser = SipParser();

Uint8List _loadGolden(File f) {
  final raw = f.readAsBytesSync();
  // Normalise to CRLF regardless of how the file was checked in.
  final text = utf8.decode(raw);
  final normalised = text.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n');
  return Uint8List.fromList(utf8.encode(normalised));
}

({
  String startLine,
  List<({String name, String value})> headers,
  Uint8List body,
})
_shape(SipMessage m) {
  final startLine = switch (m) {
    SipRequest(:final method, :final requestUri, :final sipVersion) =>
      '$method $requestUri $sipVersion',
    SipResponse(:final sipVersion, :final statusCode, :final reasonPhrase) =>
      '$sipVersion $statusCode $reasonPhrase',
  };
  final headers = <({String name, String value})>[
    for (final h in m.headers) (name: h.name, value: h.value().trim()),
  ];
  return (startLine: startLine, headers: headers, body: m.bodyBytes());
}

void main() {
  final goldenDir = Directory('test/golden');
  if (!goldenDir.existsSync()) {
    throw StateError('test/golden directory missing');
  }

  final fixtures =
      goldenDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.sip'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));

  if (fixtures.isEmpty) {
    throw StateError('no .sip goldens found under test/golden/');
  }

  group('golden round-trip', () {
    for (final f in fixtures) {
      final name = f.uri.pathSegments.last;
      test(name, () {
        final bytes = _loadGolden(f);
        final first = _parser.parse(bytes);
        final reserialised = SipWireBuilder.from(first).build();
        final second = _parser.parse(reserialised);

        final a = _shape(first);
        final b = _shape(second);

        expect(b.startLine, a.startLine, reason: 'start line drift');
        expect(b.headers, a.headers, reason: 'header (name,value) list drift');
        expect(b.body, a.body, reason: 'body drift');
      });
    }
  });
}
