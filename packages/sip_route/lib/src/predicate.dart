import 'package:meta/meta.dart';

import 'cidr.dart';
import 'message_context.dart';
import 'pseudo_var.dart';

/// A boolean predicate over a [MessageContext].
///
/// Subclasses are intentionally small and side-effect free so that
/// rule evaluation is a pure function of (rules, context).
sealed class Predicate {
  const Predicate();

  /// `true` iff this predicate matches [ctx].
  bool evaluate(MessageContext ctx);
}

/// Builders for the predicate AST. Use these instead of constructing
/// the private subclasses directly.
abstract final class Pred {
  /// Always-true predicate (useful as a default / catch-all).
  static const Predicate always = _Always();

  /// Always-false predicate (useful in tests).
  static const Predicate never = _Never();

  /// Matches when the request method equals [m] (case-insensitive).
  static Predicate method(String m) => _MethodEquals(m.toUpperCase());

  /// Matches when the request method is one of [methods].
  static Predicate methodIn(Iterable<String> methods) =>
      _MethodIn({for (final m in methods) m.toUpperCase()});

  /// Matches when the request-URI host equals [h] (case-insensitive).
  static Predicate requestHost(String h) => _RequestHost(h.toLowerCase());

  /// Matches when the request-URI user equals [u] (case-sensitive —
  /// SIP usernames are case-sensitive per RFC 3261 §19.1.4).
  static Predicate requestUser(String u) => _RequestUser(u);

  /// Matches when the request-URI host matches [pattern].
  static Predicate requestHostMatches(RegExp pattern) =>
      _RequestHostRegex(pattern);

  /// Matches when the From-URI host equals [h] (case-insensitive).
  static Predicate fromDomain(String h) => _FromDomain(h.toLowerCase());

  /// Matches when the To-URI host equals [h] (case-insensitive).
  static Predicate toDomain(String h) => _ToDomain(h.toLowerCase());

  /// Matches when a header named [name] is present (any value).
  static Predicate hasHeader(String name) => _HasHeader(name.toLowerCase());

  /// Matches when the first header named [name] has exactly [value].
  static Predicate headerEquals(String name, String value) =>
      _HeaderEquals(name.toLowerCase(), value);

  /// Matches when the source IP address literal equals [ip].
  static Predicate sourceAddress(String ip) => _SourceAddress(ip);

  /// Matches when the source IP falls inside [cidr] (e.g.
  /// `"10.0.0.0/8"`). Throws [FormatException] at build time on a
  /// malformed range.
  static Predicate sourceInCidr(String cidr) =>
      _SourceInCidr(CidrRange.parse(cidr));

  /// Generic equality against a pseudo-variable's resolved value
  /// (used by the text-DSL for `$var == "literal"`). A `null`
  /// resolution never matches.
  static Predicate pseudoVarEquals(
    String name, {
    String? arg,
    required String value,
    bool caseSensitive = true,
  }) => _PseudoVarEquals(name, arg, value, caseSensitive);

  /// Generic regex match against a pseudo-variable's resolved value
  /// (used by the text-DSL for `$var =~ "re"`). A `null` resolution
  /// never matches.
  static Predicate pseudoVarMatches(
    String name, {
    String? arg,
    required RegExp pattern,
  }) => _PseudoVarMatches(name, arg, pattern);

  /// All [children] must match.
  static Predicate and(List<Predicate> children) {
    if (children.isEmpty) return always;
    if (children.length == 1) return children.single;
    return _And(List.unmodifiable(children));
  }

  /// Any of [children] must match.
  static Predicate or(List<Predicate> children) {
    if (children.isEmpty) return never;
    if (children.length == 1) return children.single;
    return _Or(List.unmodifiable(children));
  }

  /// Negation.
  static Predicate not(Predicate child) => _Not(child);
}

// ---------------------------------------------------------------------------
// Implementations.
// ---------------------------------------------------------------------------

@immutable
final class _Always extends Predicate {
  const _Always();
  @override
  bool evaluate(MessageContext ctx) => true;
}

@immutable
final class _Never extends Predicate {
  const _Never();
  @override
  bool evaluate(MessageContext ctx) => false;
}

@immutable
final class _MethodEquals extends Predicate {
  const _MethodEquals(this.method);
  final String method;
  @override
  bool evaluate(MessageContext ctx) =>
      ctx.request.method.toUpperCase() == method;
}

@immutable
final class _MethodIn extends Predicate {
  const _MethodIn(this.methods);
  final Set<String> methods;
  @override
  bool evaluate(MessageContext ctx) =>
      methods.contains(ctx.request.method.toUpperCase());
}

@immutable
final class _RequestHost extends Predicate {
  const _RequestHost(this.host);
  final String host;
  @override
  bool evaluate(MessageContext ctx) =>
      ctx.requestUri.host.toLowerCase() == host;
}

@immutable
final class _RequestUser extends Predicate {
  const _RequestUser(this.user);
  final String user;
  @override
  bool evaluate(MessageContext ctx) => ctx.requestUri.user == user;
}

@immutable
final class _RequestHostRegex extends Predicate {
  const _RequestHostRegex(this.pattern);
  final RegExp pattern;
  @override
  bool evaluate(MessageContext ctx) => pattern.hasMatch(ctx.requestUri.host);
}

@immutable
final class _FromDomain extends Predicate {
  const _FromDomain(this.host);
  final String host;
  @override
  bool evaluate(MessageContext ctx) => ctx.from.uri.host.toLowerCase() == host;
}

@immutable
final class _ToDomain extends Predicate {
  const _ToDomain(this.host);
  final String host;
  @override
  bool evaluate(MessageContext ctx) => ctx.to.uri.host.toLowerCase() == host;
}

@immutable
final class _HasHeader extends Predicate {
  const _HasHeader(this.name);
  final String name;
  @override
  bool evaluate(MessageContext ctx) => ctx.request.firstHeader(name) != null;
}

@immutable
final class _HeaderEquals extends Predicate {
  const _HeaderEquals(this.name, this.value);
  final String name;
  final String value;
  @override
  bool evaluate(MessageContext ctx) =>
      ctx.request.firstHeader(name)?.value() == value;
}

@immutable
final class _SourceAddress extends Predicate {
  const _SourceAddress(this.address);
  final String address;
  @override
  bool evaluate(MessageContext ctx) => ctx.source?.address.address == address;
}

@immutable
final class _SourceInCidr extends Predicate {
  const _SourceInCidr(this.range);
  final CidrRange range;
  @override
  bool evaluate(MessageContext ctx) {
    final src = ctx.source?.address;
    if (src == null) return false;
    return range.contains(src);
  }
}

@immutable
final class _PseudoVarEquals extends Predicate {
  const _PseudoVarEquals(this.name, this.arg, this.value, this.caseSensitive);
  final String name;
  final String? arg;
  final String value;
  final bool caseSensitive;
  @override
  bool evaluate(MessageContext ctx) {
    final v = resolvePseudoVar(name, ctx, arg: arg);
    if (v == null) return false;
    return caseSensitive ? v == value : v.toLowerCase() == value.toLowerCase();
  }
}

@immutable
final class _PseudoVarMatches extends Predicate {
  const _PseudoVarMatches(this.name, this.arg, this.pattern);
  final String name;
  final String? arg;
  final RegExp pattern;
  @override
  bool evaluate(MessageContext ctx) {
    final v = resolvePseudoVar(name, ctx, arg: arg);
    if (v == null) return false;
    return pattern.hasMatch(v);
  }
}

@immutable
final class _And extends Predicate {
  const _And(this.children);
  final List<Predicate> children;
  @override
  bool evaluate(MessageContext ctx) {
    for (final c in children) {
      if (!c.evaluate(ctx)) return false;
    }
    return true;
  }
}

@immutable
final class _Or extends Predicate {
  const _Or(this.children);
  final List<Predicate> children;
  @override
  bool evaluate(MessageContext ctx) {
    for (final c in children) {
      if (c.evaluate(ctx)) return true;
    }
    return false;
  }
}

@immutable
final class _Not extends Predicate {
  const _Not(this.child);
  final Predicate child;
  @override
  bool evaluate(MessageContext ctx) => !child.evaluate(ctx);
}
