import 'package:meta/meta.dart';

import '../internal/parse_util.dart';
import '../parse_error.dart';

/// Parsed CSeq header (RFC 3261 §20.16): `<sequence> SP <method>`.
@immutable
final class CSeqHeader {
  const CSeqHeader({required this.sequence, required this.method});

  final int sequence;
  final String method;

  static CSeqHeader parse(String input) {
    final s = trimLws(input);
    final sp = s.indexOf(RegExp(r'\s+'));
    if (sp <= 0) {
      throw SipParseError('CSeq missing method: "$s"');
    }
    final n = int.tryParse(s.substring(0, sp));
    if (n == null || n < 0) {
      throw SipParseError('bad CSeq sequence in "$s"');
    }
    final method = trimLws(s.substring(sp + 1));
    if (method.isEmpty) {
      throw SipParseError('CSeq missing method: "$s"');
    }
    return CSeqHeader(sequence: n, method: method);
  }

  @override
  String toString() => '$sequence $method';
}
