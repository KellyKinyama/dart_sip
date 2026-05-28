import 'package:meta/meta.dart';

/// A username/password (or pre-computed HA1) for the realm.
///
/// Storing HA1 directly avoids keeping plaintext passwords on the
/// server. Use [Credentials.password] when the source of truth is a
/// password (it is hashed at verify time); use [Credentials.ha1] when
/// the store already holds H(user:realm:pass).
@immutable
final class Credentials {
  const Credentials.password(this.password) : ha1 = null;
  const Credentials.ha1(String this.ha1) : password = null;

  final String? password;
  final String? ha1;
}

/// Looks up credentials for `(username, realm)`. Return `null` when
/// the user does not exist — the caller will reject with 403 (or
/// re-challenge, depending on policy).
typedef PasswordLookup =
    Future<Credentials?> Function(String username, String realm);
