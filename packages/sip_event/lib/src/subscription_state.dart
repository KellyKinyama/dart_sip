import 'package:meta/meta.dart';

/// RFC 6665 §4.1.3 / §8.2.3 — `Subscription-State` value.
enum SubscriptionStateKind {
  active('active'),
  pending('pending'),
  terminated('terminated');

  const SubscriptionStateKind(this.token);
  final String token;

  static SubscriptionStateKind parse(String token) {
    final t = token.toLowerCase();
    for (final v in values) {
      if (v.token == t) return v;
    }
    throw FormatException('unknown Subscription-State value: $token');
  }
}

/// RFC 6665 §4.2.3 / §4.4.1 — termination reasons. Open-ended; we
/// keep the canonical set as an enum and round-trip any other token
/// via [Reason.other].
enum TerminationReason {
  deactivated,
  probation,
  rejected,
  timeout,
  giveup,
  noresource,
  invariant;

  static String? format(TerminationReason? r) => r?.name;

  static TerminationReason? parseKnown(String token) {
    for (final r in values) {
      if (r.name == token.toLowerCase()) return r;
    }
    return null;
  }
}

/// Parsed `Subscription-State` header.
///
///   Subscription-State = substate-value *( SEMI subexp-params )
///   subexp-params = "reason" EQUAL event-reason-value
///                 / "expires" EQUAL delta-seconds
///                 / "retry-after" EQUAL delta-seconds
///                 / generic-param
@immutable
final class SubscriptionStateHeader {
  const SubscriptionStateHeader({
    required this.kind,
    this.expires,
    this.retryAfter,
    this.reason,
    this.reasonRaw,
    this.params = const {},
  });

  final SubscriptionStateKind kind;

  /// Seconds until the subscription expires. Valid only for
  /// [SubscriptionStateKind.active] / [SubscriptionStateKind.pending];
  /// senders SHOULD include it.
  final int? expires;

  /// Seconds the subscriber should wait before resubscribing.
  /// RFC 6665 §4.4.1 — typically present with `probation` or
  /// `giveup`.
  final int? retryAfter;

  /// Decoded reason if it matches a known token; null otherwise.
  /// Consult [reasonRaw] for the original spelling.
  final TerminationReason? reason;

  /// Original `reason=` token spelling (may be a token unknown to
  /// [TerminationReason]). Always lower-case.
  final String? reasonRaw;

  /// Generic params other than `reason` / `expires` / `retry-after`.
  final Map<String, String?> params;

  factory SubscriptionStateHeader.parse(String raw) {
    final parts = raw.trim().split(';');
    if (parts.isEmpty || parts.first.trim().isEmpty) {
      throw const FormatException('empty Subscription-State header');
    }
    final kind = SubscriptionStateKind.parse(parts.first.trim());
    int? expires;
    int? retryAfter;
    String? reasonRaw;
    final extras = <String, String?>{};
    for (var i = 1; i < parts.length; i++) {
      final p = parts[i].trim();
      if (p.isEmpty) continue;
      final eq = p.indexOf('=');
      final name = (eq < 0 ? p : p.substring(0, eq)).trim().toLowerCase();
      String? value;
      if (eq >= 0) {
        value = p.substring(eq + 1).trim();
        if (value.length >= 2 &&
            value.codeUnitAt(0) == 0x22 &&
            value.codeUnitAt(value.length - 1) == 0x22) {
          value = value.substring(1, value.length - 1);
        }
      }
      switch (name) {
        case 'expires':
          expires = _requireInt(name, value);
        case 'retry-after':
          retryAfter = _requireInt(name, value);
        case 'reason':
          if (value == null || value.isEmpty) {
            throw const FormatException('reason= requires a value');
          }
          reasonRaw = value.toLowerCase();
        default:
          extras[name] = value;
      }
    }
    return SubscriptionStateHeader(
      kind: kind,
      expires: expires,
      retryAfter: retryAfter,
      reasonRaw: reasonRaw,
      reason: reasonRaw == null
          ? null
          : TerminationReason.parseKnown(reasonRaw),
      params: Map.unmodifiable(extras),
    );
  }

  @override
  String toString() {
    final b = StringBuffer(kind.token);
    if (expires != null) {
      b
        ..write(';expires=')
        ..write(expires);
    }
    if (retryAfter != null) {
      b
        ..write(';retry-after=')
        ..write(retryAfter);
    }
    if (reasonRaw != null) {
      b
        ..write(';reason=')
        ..write(reasonRaw);
    }
    params.forEach((k, v) {
      b.write(';');
      b.write(k);
      if (v != null) {
        b
          ..write('=')
          ..write(v);
      }
    });
    return b.toString();
  }
}

int _requireInt(String name, String? raw) {
  if (raw == null) {
    throw FormatException('$name= requires a value');
  }
  final v = int.tryParse(raw);
  if (v == null || v < 0) {
    throw FormatException('$name= must be a non-negative integer (was $raw)');
  }
  return v;
}
