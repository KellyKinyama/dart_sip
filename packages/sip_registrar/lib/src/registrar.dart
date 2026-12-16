import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'binding.dart';
import 'location_service.dart';

/// Everything a [RegistrationPolicy] needs to admit or refuse a
/// REGISTER that adds or refreshes bindings.
@immutable
final class RegistrationAttempt {
  const RegistrationAttempt({
    required this.request,
    required this.aor,
    required this.toUri,
    required this.authenticatedUser,
    required this.newContacts,
    required this.liveBindings,
  });

  final SipRequest request;

  /// Canonical address-of-record (see [canonicalAor]).
  final String aor;

  /// The `To` URI the AOR was derived from.
  final SipUri toUri;

  /// Digest username that authenticated the request, or `null` when the
  /// registrar has no authenticator.
  final String? authenticatedUser;

  /// Contacts (expires > 0) that are not currently bound to [aor].
  final List<NameAddr> newContacts;

  /// Bindings for [aor] that have not expired yet.
  final List<Binding> liveBindings;
}

/// Final response a [RegistrationPolicy] sends instead of applying the
/// REGISTER, e.g. 403 when a device limit is reached.
@immutable
final class RegistrationRejection {
  const RegistrationRejection(this.statusCode, this.reasonPhrase)
    : assert(statusCode >= 300 && statusCode < 700);

  final int statusCode;
  final String reasonPhrase;
}

/// Admission hook run after authentication and validation, before any
/// binding changes. Return `null` to proceed. Not consulted for queries
/// or for `*` de-registration.
typedef RegistrationPolicy =
    FutureOr<RegistrationRejection?> Function(RegistrationAttempt attempt);

/// RFC 3261 §10.3 SIP Registrar.
///
/// Accepts REGISTER requests and turns them into binding mutations
/// against a [LocationService]. Returns a serialized SIP response
/// (`Uint8List`) ready for a transport to write back. Stateless
/// w.r.t. transactions — wrap with a server transaction (or stateless
/// proxy) at the transport layer if 2xx retransmission absorption is
/// needed.
///
/// With an [authenticator], the digest username must also own the AOR
/// (RFC 3261 §10.3 step 5): by default it has to equal the `To` URI's
/// user part, otherwise the REGISTER gets 403. Pass [authorizeAor] to
/// map usernames to AORs differently.
///
/// One registrar can serve several domains, each its own digest realm:
/// [serves] adds domains decided at run time to [servedDomains], and
/// [authenticatorFor] picks the challenger for the `To` URI's domain
/// (instead of [authenticator]).
final class Registrar {
  Registrar({
    required this.locationService,
    required Set<String> servedDomains,
    this.defaultExpires = 3600,
    this.minExpires = 60,
    this.maxExpires = 86400,
    DigestChallenger? authenticator,
    DateTime Function()? clock,
    String Function()? toTagGenerator,
    bool Function(String username, SipUri toUri)? authorizeAor,
    this.policy,
    bool Function(String domain)? serves,
    DigestChallenger? Function(String domain)? authenticatorFor,
  }) : _servedDomains = {for (final d in servedDomains) d.toLowerCase()},
       _serves = serves,
       _authFor = authenticatorFor,
       _auth = authenticator,
       _clock = clock ?? DateTime.now,
       _toTag = toTagGenerator ?? _defaultToTagGenerator,
       _authorizeAor = authorizeAor ?? _usernameMatchesAorUser;

  final LocationService locationService;
  final Set<String> _servedDomains;
  final bool Function(String domain)? _serves;
  final DigestChallenger? Function(String domain)? _authFor;
  final int defaultExpires;
  final int minExpires;
  final int maxExpires;
  final DigestChallenger? _auth;
  final DateTime Function() _clock;
  final String Function() _toTag;
  final bool Function(String username, SipUri toUri) _authorizeAor;

  /// Optional admission hook; see [RegistrationPolicy].
  final RegistrationPolicy? policy;

  bool _isServed(String domain) =>
      _servedDomains.contains(domain) || (_serves?.call(domain) ?? false);

  static bool _usernameMatchesAorUser(String username, SipUri toUri) =>
      toUri.user == username;

  /// Process a REGISTER request and return the response wire bytes.
  ///
  /// [source] is the flow the request arrived on; it is stored in each
  /// new or refreshed [Binding.source].
  Future<Uint8List> handle(SipRequest req, {Endpoint? source}) async {
    if (req.method != 'REGISTER') {
      return _buildResponse(
        req,
        405,
        'Method Not Allowed',
        extraHeaders: const [_HeaderLine('Allow', 'REGISTER')],
      );
    }

    // With a challenger per domain, the domain comes first.
    DigestChallenger? auth = _auth;
    if (_authFor case final authFor?) {
      final String domain;
      try {
        domain = req.parseTo().uri.host.toLowerCase();
      } on SipParseError {
        return _buildResponse(req, 400, 'Bad Request');
      }
      if (!_isServed(domain)) return _buildResponse(req, 404, 'Not Found');
      auth = authFor(domain);
    }

    // Authentication (RFC 3261 §10.3 step 4, optional).
    String? authenticatedUser;
    if (auth != null) {
      final v = await auth.verifyRequest(req);
      if (v.result != AuthResult.ok) {
        final challenge = auth.buildChallenge(
          stale: v.result == AuthResult.stale,
        );
        return _buildResponse(
          req,
          401,
          'Unauthorized',
          extraHeaders: [_HeaderLine('WWW-Authenticate', challenge.toString())],
        );
      }
      authenticatedUser = v.username;
    }

    // To header gives the AOR.
    final NameAddr toAddr;
    try {
      toAddr = req.parseTo();
    } on SipParseError {
      return _buildResponse(req, 400, 'Bad Request');
    }
    final aor = canonicalAor(toAddr.uri);
    final domain = toAddr.uri.host.toLowerCase();
    if (!_isServed(domain)) {
      return _buildResponse(req, 404, 'Not Found');
    }

    // §10.3 step 5: the authenticated user must be allowed to modify
    // bindings for this AOR.
    if (authenticatedUser != null &&
        !_authorizeAor(authenticatedUser, toAddr.uri)) {
      return _buildResponse(req, 403, 'Forbidden');
    }

    // Call-ID + CSeq required (§10.3 steps 6/7).
    final callId = req.callId;
    if (callId == null) return _buildResponse(req, 400, 'Bad Request');
    final CSeqHeader cseq;
    try {
      cseq = req.parseCSeq();
    } on SipParseError {
      return _buildResponse(req, 400, 'Bad Request');
    }

    final headerExpires = _parseExpiresHeader(req);

    // Wildcard detection — must be done BEFORE parseContacts because
    // `*` is not a parsable name-addr.
    final wildcard = _hasWildcardContact(req);
    if (wildcard) {
      // Validate: exactly one Contact value, exactly "*", AND Expires: 0.
      final allContacts = _allContactValues(req);
      if (allContacts.length != 1 ||
          allContacts.single != '*' ||
          headerExpires != 0) {
        return _buildResponse(req, 400, 'Bad Request');
      }
      // Per §10.3: a "*" with Expires:0 deletes all bindings for the
      // AOR. The same-Call-ID/cseq sanity rule from §10.3 step 7 also
      // applies — refuse if any existing binding has the same Call-ID
      // and a CSeq >= ours.
      final existing = await locationService.get(aor);
      for (final b in existing) {
        if (b.callId == callId && b.cseq >= cseq.sequence) {
          return _buildResponse(req, 400, 'Bad Request');
        }
      }
      await locationService.removeAll(aor);
      return _buildResponse(
        req,
        200,
        'OK',
        bindings: const <Binding>[],
        toTag: _toTag(),
      );
    }

    // Query (no Contact at all) — return current bindings.
    final contacts = req.parseContacts();
    if (contacts.isEmpty) {
      return _buildResponse(
        req,
        200,
        'OK',
        bindings: await _liveBindings(aor),
        toTag: _toTag(),
      );
    }

    // Mutating REGISTER. Per-contact expires computation + validation.
    final desired = <_DesiredBinding>[];
    for (final c in contacts) {
      var expires = c.expires ?? headerExpires ?? defaultExpires;
      if (expires < 0) expires = 0;
      if (expires > maxExpires) expires = maxExpires;
      if (expires != 0 && expires < minExpires) {
        // §10.3 step 7: return 423 Interval Too Brief with Min-Expires.
        return _buildResponse(
          req,
          423,
          'Interval Too Brief',
          extraHeaders: [_HeaderLine('Min-Expires', minExpires.toString())],
        );
      }
      desired.add(_DesiredBinding(contact: c, expires: expires));
    }

    final existing = await locationService.get(aor);
    final byKey = <String, Binding>{
      for (final b in existing) b.contactUriKey: b,
    };
    // §10.3 step 7 ordering: same Call-ID + CSeq <= existing → reject.
    for (final d in desired) {
      final key = canonicalContactKey(d.contact.uri);
      final ex = byKey[key];
      if (ex != null && ex.callId == callId && ex.cseq >= cseq.sequence) {
        return _buildResponse(req, 400, 'Bad Request');
      }
    }

    final now = _clock();
    final admission = policy;
    if (admission != null) {
      final live = existing
          .where((b) => b.expiresAt.isAfter(now))
          .toList(growable: false);
      final liveKeys = {for (final b in live) b.contactUriKey};
      final rejection = await admission(
        RegistrationAttempt(
          request: req,
          aor: aor,
          toUri: toAddr.uri,
          authenticatedUser: authenticatedUser,
          newContacts: [
            for (final d in desired)
              if (d.expires > 0 &&
                  !liveKeys.contains(canonicalContactKey(d.contact.uri)))
                d.contact,
          ],
          liveBindings: live,
        ),
      );
      if (rejection != null) {
        return _buildResponse(
          req,
          rejection.statusCode,
          rejection.reasonPhrase,
        );
      }
    }

    for (final d in desired) {
      final key = canonicalContactKey(d.contact.uri);
      if (d.expires == 0) {
        await locationService.remove(aor, key);
        byKey.remove(key);
        continue;
      }
      final binding = Binding(
        aor: aor,
        contactUriKey: key,
        contact: _stripExpires(d.contact),
        callId: callId,
        cseq: cseq.sequence,
        expiresAt: now.add(Duration(seconds: d.expires)),
        q: d.contact.q,
        source: source,
      );
      await locationService.upsert(binding);
      byKey[key] = binding;
    }

    // 200 OK echoes all CURRENT live bindings (per §10.3 step 8).
    return _buildResponse(
      req,
      200,
      'OK',
      bindings: byKey.values
          .where((b) => b.expiresAt.isAfter(now))
          .toList(growable: false),
      toTag: _toTag(),
    );
  }

  Future<List<Binding>> _liveBindings(String aor) async {
    final now = _clock();
    final all = await locationService.get(aor);
    return all.where((b) => b.expiresAt.isAfter(now)).toList(growable: false);
  }

  static int? _parseExpiresHeader(SipRequest req) {
    final h = req.firstHeader('expires');
    if (h == null) return null;
    return int.tryParse(h.value().trim());
  }

  static bool _hasWildcardContact(SipRequest req) {
    for (final h in req.headersOf('contact')) {
      if (h.value().trim() == '*') return true;
    }
    return false;
  }

  static List<String> _allContactValues(SipRequest req) {
    final out = <String>[];
    for (final h in req.headersOf('contact')) {
      for (final piece in h.value().split(',')) {
        final t = piece.trim();
        if (t.isNotEmpty) out.add(t);
      }
    }
    return out;
  }

  NameAddr _stripExpires(NameAddr c) {
    final filtered = c.params.entries
        .where((e) => e.key != 'expires')
        .toList(growable: false);
    if (filtered.length == c.params.length) return c;
    return NameAddr(
      displayName: c.displayName,
      uri: c.uri,
      hasAngleBrackets: c.hasAngleBrackets,
      params: SipParams.fromEntries(filtered),
    );
  }

  Uint8List _buildResponse(
    SipRequest req,
    int status,
    String reason, {
    List<Binding>? bindings,
    List<_HeaderLine> extraHeaders = const <_HeaderLine>[],
    String? toTag,
  }) {
    final sb = StringBuffer()
      ..write('SIP/2.0 ')
      ..write(status)
      ..write(' ')
      ..write(reason)
      ..write('\r\n');
    // Echo all Via headers in order.
    for (final h in req.headersOf('via')) {
      sb
        ..write('Via: ')
        ..write(h.value())
        ..write('\r\n');
    }
    // From — verbatim.
    final from = req.firstHeader('from');
    if (from != null) {
      sb
        ..write('From: ')
        ..write(from.value())
        ..write('\r\n');
    }
    // To — verbatim, optionally add a to-tag for non-100 responses.
    final to = req.firstHeader('to');
    if (to != null) {
      final v = to.value();
      final needsTag =
          toTag != null && status != 100 && !v.contains(RegExp(r';\s*tag\s*='));
      sb
        ..write('To: ')
        ..write(v)
        ..write(needsTag ? ';tag=$toTag' : '')
        ..write('\r\n');
    }
    final callId = req.firstHeader('call-id');
    if (callId != null) {
      sb
        ..write('Call-ID: ')
        ..write(callId.value())
        ..write('\r\n');
    }
    final cseq = req.firstHeader('cseq');
    if (cseq != null) {
      sb
        ..write('CSeq: ')
        ..write(cseq.value())
        ..write('\r\n');
    }
    if (bindings != null) {
      final now = _clock();
      for (final b in bindings) {
        sb
          ..write('Contact: ')
          ..write(b.contact.toString())
          ..write(';expires=')
          ..write(b.expiresInSeconds(now))
          ..write('\r\n');
      }
    }
    for (final h in extraHeaders) {
      sb
        ..write(h.name)
        ..write(': ')
        ..write(h.value)
        ..write('\r\n');
    }
    sb.write('Content-Length: 0\r\n\r\n');
    return Uint8List.fromList(utf8.encode(sb.toString()));
  }
}

@immutable
class _HeaderLine {
  const _HeaderLine(this.name, this.value);
  final String name;
  final String value;
}

@immutable
class _DesiredBinding {
  const _DesiredBinding({required this.contact, required this.expires});
  final NameAddr contact;
  final int expires;
}

final _toTagRandom = Random.secure();
String _defaultToTagGenerator() {
  final bytes = List<int>.generate(6, (_) => _toTagRandom.nextInt(256));
  return base64Url.encode(bytes).replaceAll('=', '');
}
