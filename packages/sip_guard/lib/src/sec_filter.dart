/// Why a [SecFilter] denied a message.
enum SecDenyReason {
  /// Source IP was not on a non-empty allow list.
  sourceIpNotAllowed,

  /// Source IP was on the deny list.
  sourceIpDenied,

  /// From-header domain matched the deny list (exact or suffix).
  fromDomainDenied,

  /// Full From-URI matched the deny list.
  fromUriDenied,

  /// User-Agent header matched one of the deny patterns.
  userAgentDenied,
}

/// Outcome of [SecFilter.check].
sealed class SecDecision {
  const SecDecision();
}

final class SecAllow extends SecDecision {
  const SecAllow();
}

final class SecDenied extends SecDecision {
  const SecDenied({required this.reason, required this.detail});
  final SecDenyReason reason;
  final String detail;
  @override
  String toString() => 'SecDenied($reason: $detail)';
}

/// Static URI / User-Agent / source-IP allow & deny lists. Designed
/// to be reloaded out-of-band (e.g. by `ScriptHotLoader`-style file
/// watcher) — instances are immutable after construction.
///
/// All matching is case-insensitive for domains and URIs; User-Agent
/// rules are caller-supplied [RegExp]s so they pick their own case
/// rules. The `allowSourceIps` set, when non-empty, is enforced as a
/// strict whitelist — anything outside it is denied even if no deny
/// rule matches.
final class SecFilter {
  SecFilter({
    Set<String> allowSourceIps = const {},
    Set<String> denySourceIps = const {},
    Set<String> denyFromDomains = const {},
    Set<String> denyFromDomainSuffixes = const {},
    Set<String> denyFromUris = const {},
    List<RegExp> denyUserAgentPatterns = const [],
  }) : _allowSourceIps = Set<String>.unmodifiable(allowSourceIps),
       _denySourceIps = Set<String>.unmodifiable(denySourceIps),
       _denyFromDomains = Set<String>.unmodifiable({
         for (final d in denyFromDomains) d.toLowerCase(),
       }),
       _denyFromDomainSuffixes = List<String>.unmodifiable([
         for (final d in denyFromDomainSuffixes) d.toLowerCase(),
       ]),
       _denyFromUris = Set<String>.unmodifiable({
         for (final u in denyFromUris) u.toLowerCase(),
       }),
       _denyUserAgentPatterns = List<RegExp>.unmodifiable(
         denyUserAgentPatterns,
       );

  final Set<String> _allowSourceIps;
  final Set<String> _denySourceIps;
  final Set<String> _denyFromDomains;
  final List<String> _denyFromDomainSuffixes;
  final Set<String> _denyFromUris;
  final List<RegExp> _denyUserAgentPatterns;

  /// `true` if no rules are configured. A no-op filter always
  /// returns [SecAllow].
  bool get isEmpty =>
      _allowSourceIps.isEmpty &&
      _denySourceIps.isEmpty &&
      _denyFromDomains.isEmpty &&
      _denyFromDomainSuffixes.isEmpty &&
      _denyFromUris.isEmpty &&
      _denyUserAgentPatterns.isEmpty;

  /// Apply every configured rule against the request attributes
  /// supplied. Any `null` field is treated as "unknown" — rules that
  /// would have inspected it are skipped (they cannot fire).
  SecDecision check({
    String? sourceIp,
    String? fromUri,
    String? fromDomain,
    String? userAgent,
  }) {
    if (sourceIp != null) {
      if (_denySourceIps.contains(sourceIp)) {
        return SecDenied(
          reason: SecDenyReason.sourceIpDenied,
          detail: sourceIp,
        );
      }
      if (_allowSourceIps.isNotEmpty && !_allowSourceIps.contains(sourceIp)) {
        return SecDenied(
          reason: SecDenyReason.sourceIpNotAllowed,
          detail: sourceIp,
        );
      }
    }
    if (fromUri != null) {
      final low = fromUri.toLowerCase();
      if (_denyFromUris.contains(low)) {
        return SecDenied(reason: SecDenyReason.fromUriDenied, detail: fromUri);
      }
    }
    if (fromDomain != null) {
      final low = fromDomain.toLowerCase();
      if (_denyFromDomains.contains(low)) {
        return SecDenied(
          reason: SecDenyReason.fromDomainDenied,
          detail: fromDomain,
        );
      }
      for (final sfx in _denyFromDomainSuffixes) {
        if (low == sfx || low.endsWith('.$sfx')) {
          return SecDenied(
            reason: SecDenyReason.fromDomainDenied,
            detail: fromDomain,
          );
        }
      }
    }
    if (userAgent != null) {
      for (final p in _denyUserAgentPatterns) {
        if (p.hasMatch(userAgent)) {
          return SecDenied(
            reason: SecDenyReason.userAgentDenied,
            detail: userAgent,
          );
        }
      }
    }
    return const SecAllow();
  }
}
