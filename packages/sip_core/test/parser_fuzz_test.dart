/// Deterministic fuzz harness for [SipParser].
///
/// The contract under test is narrow but important: parsing arbitrary
/// bytes must EITHER return a [SipMessage] OR throw a [SipParseError].
/// Anything else (RangeError, StateError, FormatException, type cast
/// errors, unhandled exceptions) is a parser bug.
///
/// Reproducibility: every case uses a fixed seed derived from the
/// iteration index, so a failure prints the exact case that broke.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:test/test.dart';

const _parser = SipParser();
const _iterations = 2000;

void main() {
  group('SipParser fuzz', () {
    test('pure random bytes never throw outside SipParseError', () {
      for (var i = 0; i < _iterations; i++) {
        final rnd = Random(0xC0FFEE ^ i);
        final len = rnd.nextInt(2048);
        final bytes = Uint8List(len);
        for (var j = 0; j < len; j++) {
          bytes[j] = rnd.nextInt(256);
        }
        _expectParseSafe(bytes, label: 'random#$i');
      }
    });

    test('truncated valid messages never throw outside SipParseError', () {
      for (var i = 0; i < _iterations; i++) {
        final rnd = Random(0xBEEF ^ i);
        final full = _randomValidMessage(rnd);
        final cut = rnd.nextInt(full.length + 1);
        final bytes = Uint8List.sublistView(full, 0, cut);
        _expectParseSafe(bytes, label: 'truncated#$i@$cut');
      }
    });

    test('bit-flipped valid messages never throw outside SipParseError', () {
      for (var i = 0; i < _iterations; i++) {
        final rnd = Random(0xFEED ^ i);
        final full = Uint8List.fromList(_randomValidMessage(rnd));
        final flips = 1 + rnd.nextInt(8);
        for (var f = 0; f < flips; f++) {
          final pos = rnd.nextInt(full.length);
          full[pos] = full[pos] ^ (1 << rnd.nextInt(8));
        }
        _expectParseSafe(full, label: 'bitflip#$i');
      }
    });

    test('header-replacement fuzz never throws outside SipParseError', () {
      for (var i = 0; i < _iterations; i++) {
        final rnd = Random(0xABBA ^ i);
        final wire = _randomValidMessageWithReplacedHeader(rnd);
        _expectParseSafe(wire, label: 'header-replace#$i');
      }
    });

    test('content-length confusion never throws outside SipParseError', () {
      const variants = <String>[
        'Content-Length: 999999',
        'Content-Length: -1',
        'Content-Length: 0x10',
        'Content-Length:',
        'Content-Length:    ',
        'Content-Length: 18446744073709551615',
        'Content-Length: not-a-number',
      ];
      for (var i = 0; i < variants.length * 100; i++) {
        final rnd = Random(0xDEAD ^ i);
        final cl = variants[i % variants.length];
        final body = _randomBody(rnd);
        final wire = _ascii(
          'INVITE sip:bob@host SIP/2.0\r\n'
          'Via: SIP/2.0/UDP host;branch=z9hG4bK-${rnd.nextInt(1 << 24)}\r\n'
          'To: <sip:bob@host>\r\n'
          'From: <sip:alice@host>;tag=t\r\n'
          'Call-ID: c-${rnd.nextInt(1 << 24)}\r\n'
          'CSeq: 1 INVITE\r\n'
          '$cl\r\n'
          '\r\n',
        );
        final full = Uint8List(wire.length + body.length)
          ..setRange(0, wire.length, wire)
          ..setRange(wire.length, wire.length + body.length, body);
        _expectParseSafe(full, label: 'content-length#$i:$cl');
      }
    });

    test('SipUri.parse: random bytes never throw outside SipParseError', () {
      for (var i = 0; i < _iterations; i++) {
        final rnd = Random(0x5051 ^ i);
        final len = rnd.nextInt(256);
        final sb = StringBuffer();
        for (var j = 0; j < len; j++) {
          sb.writeCharCode(32 + rnd.nextInt(95));
        }
        _expectUriParseSafe(sb.toString(), label: 'uri-rand#$i');
      }
    });

    test('SipUri.parse: mutated valid URIs never throw outside SipParseError',
        () {
      for (var i = 0; i < _iterations; i++) {
        final rnd = Random(0xB10C ^ i);
        final uri = _randUri(rnd);
        final mutated = _mutateString(rnd, uri);
        _expectUriParseSafe(mutated, label: 'uri-mut#$i:$mutated');
      }
    });
  });
}

void _expectParseSafe(Uint8List bytes, {required String label}) {
  try {
    _parser.parse(bytes);
  } on SipParseError {
    // allowed
  } catch (e, st) {
    fail(
      'parser raised non-SipParseError on $label '
      '(${bytes.length} bytes): ${e.runtimeType}: $e\n$st',
    );
  }
}

void _expectUriParseSafe(String s, {required String label}) {
  try {
    SipUri.parse(s);
  } on SipParseError {
    // allowed
  } catch (e, st) {
    fail(
      'SipUri.parse raised non-SipParseError on $label: '
      '${e.runtimeType}: $e\n$st',
    );
  }
}

String _mutateString(Random r, String s) {
  if (s.isEmpty) return s;
  final units = s.codeUnits.toList();
  final mutations = 1 + r.nextInt(4);
  for (var i = 0; i < mutations; i++) {
    final action = r.nextInt(4);
    switch (action) {
      case 0:
        // bit flip
        final pos = r.nextInt(units.length);
        units[pos] = (units[pos] ^ (1 << r.nextInt(7))) & 0x7F;
      case 1:
        // delete
        if (units.length > 1) units.removeAt(r.nextInt(units.length));
      case 2:
        // insert junk
        units.insert(r.nextInt(units.length + 1), 32 + r.nextInt(95));
      default:
        // duplicate run
        final pos = r.nextInt(units.length);
        units.insert(pos, units[pos]);
    }
  }
  return String.fromCharCodes(units);
}

// ---------------- corpus generators ----------------

final _methods = <String>[
  'INVITE',
  'ACK',
  'BYE',
  'CANCEL',
  'REGISTER',
  'OPTIONS',
  'INFO',
  'PRACK',
  'UPDATE',
  'MESSAGE',
  'NOTIFY',
  'REFER',
  'PUBLISH',
  'SUBSCRIBE',
];

final _knownHeaders = <String>[
  'Via',
  'From',
  'To',
  'Call-ID',
  'CSeq',
  'Max-Forwards',
  'Contact',
  'Content-Type',
  'Content-Length',
  'Allow',
  'Supported',
  'Require',
  'Record-Route',
  'Route',
  'Authorization',
  'WWW-Authenticate',
  'Proxy-Authenticate',
  'Proxy-Authorization',
  'Expires',
  'Min-Expires',
  'Subject',
  'User-Agent',
];

String _randHost(Random r) {
  const alpha = 'abcdefghijklmnopqrstuvwxyz';
  final n = 3 + r.nextInt(8);
  final sb = StringBuffer();
  for (var i = 0; i < n; i++) {
    sb.write(alpha[r.nextInt(alpha.length)]);
  }
  return sb.toString();
}

String _randUser(Random r) =>
    '${_randHost(r)}${r.nextBool() ? r.nextInt(1000) : ''}';

String _randBranch(Random r) =>
    'z9hG4bK-${r.nextInt(1 << 30).toRadixString(36)}';

String _randUri(Random r) {
  final scheme = r.nextBool() ? 'sip' : 'sips';
  final user = r.nextBool() ? '${_randUser(r)}@' : '';
  final port = r.nextBool() ? ':${1024 + r.nextInt(60000)}' : '';
  final transport = r.nextBool()
      ? ';transport=${['udp', 'tcp', 'tls', 'ws', 'wss'][r.nextInt(5)]}'
      : '';
  return '$scheme:$user${_randHost(r)}.test$port$transport';
}

Uint8List _randomValidMessage(Random r, {bool withBody = true}) {
  final isResponse = r.nextInt(4) == 0;
  final method = _methods[r.nextInt(_methods.length)];
  final branch = _randBranch(r);
  final callId = '${_randHost(r)}-${r.nextInt(1 << 20)}';
  final cseq = '${1 + r.nextInt(1000)} $method';
  final from = '<${_randUri(r)}>;tag=${_randHost(r)}';
  final to = '<${_randUri(r)}>${r.nextBool() ? ';tag=${_randHost(r)}' : ''}';
  final via = 'SIP/2.0/UDP ${_randHost(r)}:${5000 + r.nextInt(1000)}'
      ';branch=$branch';
  final body = (withBody && r.nextBool()) ? _randomBody(r) : Uint8List(0);
  final contentType = body.isEmpty ? '' : 'Content-Type: application/sdp\r\n';
  final startLine = isResponse
      ? 'SIP/2.0 ${100 + r.nextInt(600)} ${_randHost(r).toUpperCase()}'
      : '$method ${_randUri(r)} SIP/2.0';
  final head = _ascii(
    '$startLine\r\n'
    'Via: $via\r\n'
    'Max-Forwards: ${r.nextInt(70)}\r\n'
    'To: $to\r\n'
    'From: $from\r\n'
    'Call-ID: $callId\r\n'
    'CSeq: $cseq\r\n'
    '${contentType}Content-Length: ${body.length}\r\n'
    '\r\n',
  );
  final out = Uint8List(head.length + body.length)
    ..setRange(0, head.length, head)
    ..setRange(head.length, head.length + body.length, body);
  return out;
}

Uint8List _randomValidMessageWithReplacedHeader(Random r) {
  // Bodyless so we can safely round-trip through utf8.decode.
  final src = utf8.decode(_randomValidMessage(r, withBody: false));
  final lines = src.split('\r\n').toList();
  if (lines.length < 3) return _ascii(src);
  // Replace one header line (skip start-line at 0).
  final idx = 1 + r.nextInt(lines.length - 2);
  final replacement = _randomGarbageHeaderLine(r);
  lines[idx] = replacement;
  return _ascii(lines.join('\r\n'));
}

String _randomGarbageHeaderLine(Random r) {
  final kind = r.nextInt(6);
  switch (kind) {
    case 0:
      // Known header name, garbage value.
      return '${_knownHeaders[r.nextInt(_knownHeaders.length)]}: '
          '${_garbageAscii(r, 1 + r.nextInt(64))}';
    case 1:
      // Header with embedded NUL or control chars.
      return 'X-Junk: ${String.fromCharCodes([
            r.nextInt(32),
            r.nextInt(32),
            65 + r.nextInt(26),
          ])}';
    case 2:
      // No colon at all.
      return _garbageAscii(r, 1 + r.nextInt(32));
    case 3:
      // Empty name.
      return ': value-${r.nextInt(1000)}';
    case 4:
      // Very long name.
      return '${'A' * (1 + r.nextInt(512))}: ok';
    default:
      // Very long value.
      return 'X-Long: ${'b' * (1 + r.nextInt(2048))}';
  }
}

String _garbageAscii(Random r, int len) {
  final sb = StringBuffer();
  for (var i = 0; i < len; i++) {
    sb.writeCharCode(32 + r.nextInt(95));
  }
  return sb.toString();
}

Uint8List _randomBody(Random r) {
  final len = r.nextInt(256);
  final out = Uint8List(len);
  for (var i = 0; i < len; i++) {
    out[i] = r.nextInt(256);
  }
  return out;
}

Uint8List _ascii(String s) => Uint8List.fromList(utf8.encode(s));
