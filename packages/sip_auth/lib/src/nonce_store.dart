import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Server-side nonce tracking.
///
/// Implementations must support concurrent (single-isolate) issue/check
/// calls. They are also responsible for replay protection: a nonce
/// counter (`nc`) must increase strictly across reuses of the same
/// nonce, and the nonce itself must expire after a configurable TTL.
abstract interface class NonceStore {
  /// Mint a fresh nonce. The returned value is opaque and must be
  /// safe to embed verbatim in a quoted-string header parameter.
  String issue();

  /// Validate that [nonce] was issued by this store, has not expired,
  /// and that [nc] (parsed as 8-hex per RFC 7616) is strictly greater
  /// than the highest `nc` previously accepted for this nonce.
  ///
  /// When [qop] is `null` (RFC 2069), [nc] may be `null` and only the
  /// existence + TTL check is performed.
  NonceCheck check(String nonce, {String? nc, String? qop});

  /// Wipe expired entries. Called opportunistically by the challenger
  /// on every issue; safe to call manually.
  void sweep();
}

/// Outcome of validating a nonce + nc pair.
enum NonceCheck {
  ok,

  /// Nonce expired or unknown — caller should re-challenge with
  /// `stale=true` so the client re-uses its credentials seamlessly.
  stale,

  /// `nc` did not strictly increase — likely replay.
  replay,
}

/// Default in-memory nonce store with TTL + per-nonce `nc` watermark.
class InMemoryNonceStore implements NonceStore {
  InMemoryNonceStore({
    this.ttl = const Duration(minutes: 5),
    DateTime Function()? clock,
    Random? random,
  }) : _clock = clock ?? DateTime.now,
       _random = random ?? Random.secure();

  final Duration ttl;
  final DateTime Function() _clock;
  final Random _random;

  final Map<String, _Entry> _entries = <String, _Entry>{};

  @override
  String issue() {
    sweep();
    final bytes = Uint8List(18);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = _random.nextInt(256);
    }
    // URL-safe base64 → no '/', '+', '=' to avoid quoting issues.
    final nonce = base64Url.encode(bytes).replaceAll('=', '');
    _entries[nonce] = _Entry(issuedAt: _clock(), highestNc: 0);
    return nonce;
  }

  @override
  NonceCheck check(String nonce, {String? nc, String? qop}) {
    final entry = _entries[nonce];
    if (entry == null) return NonceCheck.stale;
    if (_clock().difference(entry.issuedAt) > ttl) {
      _entries.remove(nonce);
      return NonceCheck.stale;
    }
    if (qop == null) return NonceCheck.ok;
    if (nc == null) return NonceCheck.replay;
    final parsed = int.tryParse(nc, radix: 16);
    if (parsed == null) return NonceCheck.replay;
    if (parsed <= entry.highestNc) return NonceCheck.replay;
    entry.highestNc = parsed;
    return NonceCheck.ok;
  }

  @override
  void sweep() {
    final now = _clock();
    _entries.removeWhere((_, e) => now.difference(e.issuedAt) > ttl);
  }

  @visibleForTesting
  int get size => _entries.length;
}

class _Entry {
  _Entry({required this.issuedAt, required this.highestNc});
  final DateTime issuedAt;
  int highestNc;
}
