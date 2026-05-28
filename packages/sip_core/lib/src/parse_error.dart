/// Thrown by the parser when the input is not a syntactically valid
/// SIP message. The [offset] is a byte offset into the input buffer
/// pointing at (or near) the location that failed to parse.
final class SipParseError implements Exception {
  SipParseError(this.message, {this.offset = -1});

  final String message;
  final int offset;

  @override
  String toString() => offset >= 0
      ? 'SipParseError@$offset: $message'
      : 'SipParseError: $message';
}
