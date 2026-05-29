import 'dart:convert';

import 'message_context.dart';

/// Resolver function for one Kamailio-style pseudo-variable.
///
/// [arg] is the parenthesised argument, e.g. for `$hdr(From)` the
/// resolver receives `arg = 'From'`. Resolvers for variables that do
/// not take an argument should ignore [arg]. Returning `null` means
/// "value not present"; the template engine renders that as the
/// empty string.
typedef PseudoVarResolver = String? Function(MessageContext ctx, String? arg);

/// Registry of supported pseudo-variables. Keys are the name that
/// appears after `$` in a template (case-sensitive — Kamailio uses
/// `$fU` for From-username and `$fu` for From-URI).
///
/// Leg 1 ships the core read-only set; modifying pseudos
/// (`$rU = ...`) are not in scope.
const Map<String, PseudoVarResolver> defaultPseudoVars = {
  // Request line.
  'rm': _rm,
  'ru': _ru,
  'rU': _rUu,
  'rd': _rd,
  'rp': _rp,
  // From.
  'fu': _fu,
  'fU': _fUu,
  'fd': _fd,
  'ft': _ft,
  // To.
  'tu': _tu,
  'tU': _tUu,
  'td': _td,
  'tt': _tt,
  // Call identification.
  'ci': _ci,
  'cs': _cs,
  'cm': _cm,
  // Body.
  'mb': _mb,
  'ml': _ml,
  // Transport / source.
  'si': _si,
  'sp': _sp,
  'rt': _rt,
  // Generic header accessor: $hdr(Name).
  'hdr': _hdr,
};

/// `true` iff [name] is a known pseudo-variable.
bool isKnownPseudoVar(String name) => defaultPseudoVars.containsKey(name);

/// Names of all built-in pseudo-variables.
Iterable<String> get knownPseudoVarNames => defaultPseudoVars.keys;

/// Resolve a single pseudo-variable. Returns `null` if [name] is
/// unknown OR if the requested value is absent from [ctx].
String? resolvePseudoVar(
  String name,
  MessageContext ctx, {
  String? arg,
  Map<String, PseudoVarResolver>? extra,
}) {
  final fn = extra?[name] ?? defaultPseudoVars[name];
  if (fn == null) return null;
  return fn(ctx, arg);
}

// ---------------------------------------------------------------------------
// Resolvers.
// ---------------------------------------------------------------------------

String? _rm(MessageContext c, String? _) => c.request.method;
String? _ru(MessageContext c, String? _) => c.request.requestUri;
String? _rUu(MessageContext c, String? _) => c.requestUri.user;
String? _rd(MessageContext c, String? _) => c.requestUri.host;
String? _rp(MessageContext c, String? _) => c.requestUri.port?.toString();

String? _fu(MessageContext c, String? _) => c.from.uri.toString();
String? _fUu(MessageContext c, String? _) => c.from.uri.user;
String? _fd(MessageContext c, String? _) => c.from.uri.host;
String? _ft(MessageContext c, String? _) => c.from.tag;

String? _tu(MessageContext c, String? _) => c.to.uri.toString();
String? _tUu(MessageContext c, String? _) => c.to.uri.user;
String? _td(MessageContext c, String? _) => c.to.uri.host;
String? _tt(MessageContext c, String? _) => c.to.tag;

String? _ci(MessageContext c, String? _) => c.request.callId;
String? _cs(MessageContext c, String? _) => c.cseq.sequence.toString();
String? _cm(MessageContext c, String? _) => c.cseq.method;

String? _mb(MessageContext c, String? _) {
  if (c.request.bodyLength == 0) return null;
  return utf8.decode(c.request.bodyBytes(), allowMalformed: true);
}

String? _ml(MessageContext c, String? _) => c.request.bodyLength.toString();

String? _si(MessageContext c, String? _) => c.source?.address.address;
String? _sp(MessageContext c, String? _) => c.source?.port.toString();
String? _rt(MessageContext c, String? _) => c.source?.protocol.token;

String? _hdr(MessageContext c, String? arg) {
  if (arg == null || arg.isEmpty) return null;
  return c.request.firstHeader(arg.toLowerCase())?.value();
}
