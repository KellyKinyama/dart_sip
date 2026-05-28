import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';

import 'digest.dart';

/// Client-side helper that answers a [DigestChallenger] challenge.
///
/// Primarily used by tests and any embedded UA inside this codebase;
/// production clients are external SIP endpoints.
final class DigestResponder {
  DigestResponder({Random? random})
    : _random = random ?? Random.secure(),
      _ncCounters = <String, int>{};

  final Random _random;
  final Map<String, int> _ncCounters;

  /// Build an `Authorization` (or `Proxy-Authorization`) value for the
  /// given request line, given the server's challenge and the user's
  /// password. Increments the internal `nc` counter for this nonce.
  AuthHeader answer({
    required AuthHeader challenge,
    required String method,
    required String digestUri,
    required String username,
    required String password,
  }) {
    if (challenge.scheme != 'digest') {
      throw ArgumentError('not a Digest challenge: ${challenge.scheme}');
    }
    final realm = challenge.params['realm'];
    final nonce = challenge.params['nonce'];
    if (realm == null || nonce == null) {
      throw ArgumentError('challenge missing realm/nonce');
    }
    final qop = _pickQop(challenge.params['qop']);
    final algo = DigestAlgorithm.parse(challenge.params['algorithm']);

    final ha1 = computeHa1(
      algorithm: algo,
      username: username,
      realm: realm,
      password: password,
    );
    final ha2 = computeHa2(
      algorithm: algo,
      method: method,
      digestUri: digestUri,
    );

    String? ncHex;
    String? cnonce;
    if (qop != null) {
      final next = (_ncCounters[nonce] ?? 0) + 1;
      _ncCounters[nonce] = next;
      ncHex = next.toRadixString(16).padLeft(8, '0');
      cnonce = _generateCnonce();
    }

    final response = computeResponse(
      algorithm: algo,
      ha1: ha1,
      ha2: ha2,
      nonce: nonce,
      qop: qop,
      nc: ncHex,
      cnonce: cnonce,
    );

    final entries = <MapEntry<String, String?>>[
      MapEntry('username', username),
      MapEntry('realm', realm),
      MapEntry('nonce', nonce),
      MapEntry('uri', digestUri),
      MapEntry('response', response),
      MapEntry('algorithm', algo.token),
      if (qop != null) ...[
        MapEntry('qop', qop),
        MapEntry('nc', ncHex!),
        MapEntry('cnonce', cnonce!),
      ],
      if (challenge.params['opaque'] != null)
        MapEntry('opaque', challenge.params['opaque']),
    ];
    return AuthHeader(
      scheme: 'Digest',
      params: SipParams.fromEntries(entries),
    );
  }

  String _generateCnonce() {
    final bytes = Uint8List(12);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = _random.nextInt(256);
    }
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  static String? _pickQop(String? offered) {
    if (offered == null) return null;
    for (final q in offered.split(',')) {
      if (q.trim().toLowerCase() == 'auth') return 'auth';
    }
    return null;
  }
}
