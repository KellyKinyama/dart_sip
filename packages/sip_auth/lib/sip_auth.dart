/// RFC 3261 §22 / RFC 7616 HTTP Digest authentication for SIP.
///
/// Server side: [DigestChallenger] issues `WWW-Authenticate` /
/// `Proxy-Authenticate` headers and verifies `Authorization` /
/// `Proxy-Authorization` credentials against a pluggable
/// [PasswordLookup]. Nonces are minted and tracked by a [NonceStore].
///
/// Client side: [DigestResponder] is a small helper used by tests
/// (and by any embedded UA) to answer a challenge.
library;

export 'src/credentials.dart';
export 'src/digest.dart';
export 'src/digest_challenger.dart';
export 'src/digest_responder.dart';
export 'src/nonce_store.dart';
