import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';

import 'credentials.dart';
import 'digest.dart';
import 'nonce_store.dart';

/// Outcome of validating one set of credentials against a request.
enum AuthResult {
  ok,

  /// No credentials at all → caller should reply 401/407 with a fresh
  /// challenge.
  missing,

  /// Credentials present but malformed or for an unknown user.
  badCredentials,

  /// Nonce stale → caller should re-challenge with `stale=true`.
  stale,
}

@immutable
final class DigestVerdict {
  const DigestVerdict({required this.result, this.username, this.realm});
  final AuthResult result;
  final String? username;
  final String? realm;

  bool get authenticated => result == AuthResult.ok;
}

/// Server-side Digest authenticator.
///
/// Use [verifyRequest] on inbound REGISTER / INVITE etc.; on a non-OK
/// verdict, call [buildChallenge] to obtain the value for the
/// `WWW-Authenticate` (UAS, 401) or `Proxy-Authenticate` (proxy, 407)
/// header.
final class DigestChallenger {
  DigestChallenger({
    required this.realm,
    required this.passwordLookup,
    NonceStore? nonceStore,
    this.algorithm = DigestAlgorithm.md5,
    this.qop = 'auth',
    this.opaque,
  }) : nonceStore = nonceStore ?? InMemoryNonceStore();

  final String realm;
  final PasswordLookup passwordLookup;
  final NonceStore nonceStore;
  final DigestAlgorithm algorithm;

  /// `qop` advertised in challenges; pass `null` to issue legacy
  /// RFC 2069 challenges (not recommended).
  final String? qop;
  final String? opaque;

  /// Build a fresh challenge value (without the `Digest ` scheme
  /// prefix — use [AuthHeader.toString] to serialize).
  AuthHeader buildChallenge({bool stale = false}) {
    final params = <MapEntry<String, String?>>[
      MapEntry('realm', realm),
      MapEntry('nonce', nonceStore.issue()),
      MapEntry('algorithm', algorithm.token),
      if (qop != null) MapEntry('qop', qop),
      if (opaque != null) MapEntry('opaque', opaque),
      if (stale) const MapEntry('stale', 'true'),
    ];
    return AuthHeader(
      scheme: 'digest',
      params: SipParams.fromEntries(params),
    );
  }

  /// Verify any credentials present on [request] under [headerName]
  /// (typically `authorization` for UAS, `proxy-authorization` for a
  /// proxy).
  Future<DigestVerdict> verifyRequest(
    SipRequest request, {
    String headerName = 'authorization',
  }) async {
    final headers = headerName == 'proxy-authorization'
        ? request.parseProxyAuthorizations()
        : request.parseAuthorizations();
    if (headers.isEmpty) {
      return const DigestVerdict(result: AuthResult.missing);
    }
    final ours = headers.firstWhere(
      (h) =>
          h.scheme == 'digest' &&
          (h.params['realm']?.toLowerCase() == realm.toLowerCase()),
      orElse: () => const AuthHeader(scheme: '', params: SipParams.empty),
    );
    if (ours.scheme.isEmpty) {
      return const DigestVerdict(result: AuthResult.missing);
    }
    return _verifyOne(request, ours);
  }

  Future<DigestVerdict> _verifyOne(SipRequest request, AuthHeader cred) async {
    final p = cred.params;
    final username = p['username'];
    final nonce = p['nonce'];
    final responseHex = p['response'];
    final uri = p['uri'];
    if (username == null ||
        nonce == null ||
        responseHex == null ||
        uri == null) {
      return const DigestVerdict(result: AuthResult.badCredentials);
    }
    final reqQop = p['qop'];
    final nc = p['nc'];
    final cnonce = p['cnonce'];
    final algo = DigestAlgorithm.parse(p['algorithm']);

    final nonceCheck = nonceStore.check(nonce, nc: nc, qop: reqQop);
    if (nonceCheck == NonceCheck.stale) {
      return DigestVerdict(
        result: AuthResult.stale,
        username: username,
        realm: realm,
      );
    }
    if (nonceCheck == NonceCheck.replay) {
      return DigestVerdict(
        result: AuthResult.badCredentials,
        username: username,
        realm: realm,
      );
    }

    final creds = await passwordLookup(username, realm);
    if (creds == null) {
      return DigestVerdict(
        result: AuthResult.badCredentials,
        username: username,
        realm: realm,
      );
    }
    final ha1 =
        creds.ha1 ??
        computeHa1(
          algorithm: algo,
          username: username,
          realm: realm,
          password: creds.password!,
        );
    final ha2 = computeHa2(
      algorithm: algo,
      method: request.method,
      digestUri: uri,
    );
    final expected = computeResponse(
      algorithm: algo,
      ha1: ha1,
      ha2: ha2,
      nonce: nonce,
      qop: reqQop,
      nc: nc,
      cnonce: cnonce,
    );
    if (_constantTimeEq(expected, responseHex)) {
      return DigestVerdict(
        result: AuthResult.ok,
        username: username,
        realm: realm,
      );
    }
    return DigestVerdict(
      result: AuthResult.badCredentials,
      username: username,
      realm: realm,
    );
  }

  static bool _constantTimeEq(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}
