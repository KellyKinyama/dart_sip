import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;

/// Supported Digest hash algorithms (RFC 7616).
enum DigestAlgorithm {
  md5('MD5'),
  sha256('SHA-256');

  const DigestAlgorithm(this.token);

  /// Wire token (e.g. `MD5`, `SHA-256`). Case-insensitive on parse.
  final String token;

  /// Parse a wire token. `null` / absent defaults to [md5] per RFC 7616.
  static DigestAlgorithm parse(String? token) {
    if (token == null) return DigestAlgorithm.md5;
    switch (token.trim().toLowerCase()) {
      case 'md5':
        return DigestAlgorithm.md5;
      case 'sha-256':
      case 'sha256':
        return DigestAlgorithm.sha256;
      default:
        throw ArgumentError.value(token, 'algorithm', 'unsupported digest');
    }
  }
}

String digestHex(DigestAlgorithm algo, String input) {
  final bytes = utf8.encode(input);
  return _digestBytesHex(algo, bytes);
}

String digestHexBytes(DigestAlgorithm algo, Uint8List input) =>
    _digestBytesHex(algo, input);

String _digestBytesHex(DigestAlgorithm algo, List<int> input) {
  switch (algo) {
    case DigestAlgorithm.md5:
      return c.md5.convert(input).toString();
    case DigestAlgorithm.sha256:
      return c.sha256.convert(input).toString();
  }
}

/// HA1 = H(username:realm:password).
String computeHa1({
  required DigestAlgorithm algorithm,
  required String username,
  required String realm,
  required String password,
}) => digestHex(algorithm, '$username:$realm:$password');

/// HA2 = H(method:digestUri).
String computeHa2({
  required DigestAlgorithm algorithm,
  required String method,
  required String digestUri,
}) => digestHex(algorithm, '$method:$digestUri');

/// Final `response` value (RFC 7616 §3.4.1).
///
/// When [qop] is `auth`, [nc] and [cnonce] are required.
/// When [qop] is `null`, the legacy RFC 2069 form is used.
String computeResponse({
  required DigestAlgorithm algorithm,
  required String ha1,
  required String ha2,
  required String nonce,
  String? qop,
  String? nc,
  String? cnonce,
}) {
  if (qop == null) {
    return digestHex(algorithm, '$ha1:$nonce:$ha2');
  }
  if (nc == null || cnonce == null) {
    throw ArgumentError('nc and cnonce required when qop is set');
  }
  return digestHex(algorithm, '$ha1:$nonce:$nc:$cnonce:$qop:$ha2');
}
