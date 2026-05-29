import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';

import 'event_header.dart';
import 'subscription.dart';
import 'subscription_state.dart';
import 'subscription_store.dart';

/// Outcome of a single inbound SUBSCRIBE pass.
@immutable
final class SubscribeOutcome {
  const SubscribeOutcome({
    required this.statusCode,
    required this.reason,
    required this.wire,
    this.subscription,
    this.previousState,
  });

  /// SIP status code that was returned (200, 423, 489, 481, 400, ...).
  final int statusCode;

  /// Reason phrase that was returned.
  final String reason;

  /// Serialised response, ready for the transport to write back.
  final Uint8List wire;

  /// Stored / refreshed / terminated subscription. `null` when the
  /// request was rejected before reaching the store (400, 489, 423).
  final Subscription? subscription;

  /// State BEFORE this SUBSCRIBE was processed. `null` for an initial
  /// SUBSCRIBE (no prior record). Useful to decide whether to emit an
  /// immediate NOTIFY on the new dialog.
  final SubscriptionStateKind? previousState;

  bool get isInitial => subscription != null && previousState == null;
  bool get isRefresh =>
      subscription != null && previousState == SubscriptionStateKind.active;
  bool get isTermination =>
      subscription?.state == SubscriptionStateKind.terminated;
}

/// RFC 6665 §4.2 server-side SUBSCRIBE handler.
///
/// Returns a [SubscribeOutcome] containing the response wire bytes
/// and (on success) the upserted [Subscription]. The caller is
/// responsible for actually sending the response and for emitting an
/// immediate NOTIFY (RFC 6665 §4.2.2) — leg 1 stops short of wiring
/// these into a transport so the same handler is reusable from
/// `sip_proxy`, a stand-alone notifier, or a UAS.
final class SubscribeHandler {
  SubscribeHandler({
    required this.registry,
    required this.store,
    required this.contact,
    DigestChallenger? authenticator,
    String authHeaderName = 'authorization',
    DateTime Function()? clock,
    String Function()? toTagGenerator,
  }) : _auth = authenticator,
       _authHeader = authHeaderName,
       _clock = clock ?? DateTime.now,
       _toTag = toTagGenerator ?? _defaultToTag;

  final EventPackageRegistry registry;
  final SubscriptionStore store;
  final DigestChallenger? _auth;
  final String _authHeader;

  /// Local Contact URI value (e.g. `<sip:notifier@host:5060>`) to
  /// stamp on 200 OK so subsequent in-dialog NOTIFYs can be routed
  /// back to us.
  final String contact;

  final DateTime Function() _clock;
  final String Function() _toTag;

  Future<SubscribeOutcome> handle(SipRequest req) async {
    if (req.method != 'SUBSCRIBE') {
      return _reject(
        req,
        405,
        'Method Not Allowed',
        extra: const [('Allow', 'SUBSCRIBE, NOTIFY')],
      );
    }

    if (_auth != null) {
      final v = await _auth.verifyRequest(req, headerName: _authHeader);
      if (v.result != AuthResult.ok) {
        final challenge = _auth.buildChallenge(
          stale: v.result == AuthResult.stale,
        );
        final hdr = _authHeader == 'proxy-authorization'
            ? 'Proxy-Authenticate'
            : 'WWW-Authenticate';
        final code = _authHeader == 'proxy-authorization' ? 407 : 401;
        return _reject(
          req,
          code,
          code == 407 ? 'Proxy Authentication Required' : 'Unauthorized',
          extra: [(hdr, challenge.toString())],
        );
      }
    }

    // Event header (RFC 6665 §8.2.1 — mandatory on SUBSCRIBE).
    final eventH = req.firstHeader('event');
    if (eventH == null) {
      return _reject(req, 400, 'Missing Event Header');
    }
    final EventHeader event;
    try {
      event = EventHeader.parse(eventH.value());
    } on FormatException {
      return _reject(req, 400, 'Malformed Event Header');
    }
    final pkg = registry.lookup(event.packageName);
    if (pkg == null) {
      return _reject(
        req,
        489,
        'Bad Event',
        extra: [('Allow-Events', registry.registeredNames.join(', '))],
      );
    }

    // Required dialog identifiers.
    final callId = req.callId;
    if (callId == null) return _reject(req, 400, 'Missing Call-ID');
    final NameAddr from;
    final NameAddr to;
    final CSeqHeader cseq;
    try {
      from = req.parseFrom();
      to = req.parseTo();
      cseq = req.parseCSeq();
    } on SipParseError {
      return _reject(req, 400, 'Malformed Dialog Headers');
    }
    final fromTag = from.params['tag'];
    if (fromTag == null || fromTag.isEmpty) {
      return _reject(req, 400, 'Missing From tag');
    }

    // Requested Expires (RFC 6665 §4.1.2.1).
    final requested = _parseExpires(req) ?? pkg.defaultExpires;
    if (requested != 0 && requested < pkg.minExpires) {
      return _reject(
        req,
        423,
        'Interval Too Brief',
        extra: [('Min-Expires', pkg.minExpires.toString())],
      );
    }
    final grantedExpires = requested == 0
        ? 0
        : (requested > pkg.maxExpires ? pkg.maxExpires : requested);

    // Mid-dialog SUBSCRIBE carries the local tag (our previously
    // assigned to-tag). Initial SUBSCRIBE: To has no tag.
    final existingToTag = to.params['tag'];
    final String responseToTag;
    Subscription? existing;
    SubscriptionStateKind? previousState;

    if (existingToTag != null && existingToTag.isNotEmpty) {
      responseToTag = existingToTag;
      final id = SubscriptionId(
        callId: callId,
        fromTag: fromTag,
        toTag: existingToTag,
        eventPackage: pkg.name,
        eventId: event.id,
      );
      existing = await store.getById(id);
      if (existing == null) {
        // Mid-dialog SUBSCRIBE for an unknown subscription — RFC 6665
        // §4.4.1 says respond 481 Subscription Does Not Exist.
        return _reject(req, 481, 'Subscription Does Not Exist');
      }
      if (cseq.sequence <= existing.lastEventCseq) {
        // RFC 3261 §12.2.2 — out-of-order in-dialog request.
        return _reject(req, 500, 'Out-of-order CSeq');
      }
      previousState = existing.state;
    } else {
      responseToTag = _toTag();
    }

    final now = _clock();
    final id =
        existing?.id ??
        SubscriptionId(
          callId: callId,
          fromTag: fromTag,
          toTag: responseToTag,
          eventPackage: pkg.name,
          eventId: event.id,
        );

    final Subscription updated;
    if (grantedExpires == 0) {
      // Termination by subscriber (RFC 6665 §4.4.1).
      updated =
          (existing ??
                  Subscription(
                    id: id,
                    subscriberAor: _aorOf(from),
                    resourceAor: _aorOf(to),
                    state: SubscriptionStateKind.pending,
                    expiresAt: now,
                    localCseq: 0,
                    lastEventCseq: cseq.sequence,
                  ))
              .copyWith(
                state: SubscriptionStateKind.terminated,
                expiresAt: now,
                lastEventCseq: cseq.sequence,
              );
    } else {
      final newExpiresAt = now.add(Duration(seconds: grantedExpires));
      updated = existing == null
          ? Subscription(
              id: id,
              subscriberAor: _aorOf(from),
              resourceAor: _aorOf(to),
              state: SubscriptionStateKind.active,
              expiresAt: newExpiresAt,
              localCseq: 0,
              lastEventCseq: cseq.sequence,
            )
          : existing.copyWith(
              state: SubscriptionStateKind.active,
              expiresAt: newExpiresAt,
              lastEventCseq: cseq.sequence,
            );
    }
    await store.upsert(updated);

    final wire = _buildOk(
      req,
      toTag: responseToTag,
      expires: grantedExpires,
      contact: contact,
    );
    return SubscribeOutcome(
      statusCode: 200,
      reason: 'OK',
      wire: wire,
      subscription: updated,
      previousState: previousState,
    );
  }

  SubscribeOutcome _reject(
    SipRequest req,
    int code,
    String reason, {
    List<(String, String)> extra = const [],
  }) {
    final bytes = _buildStatusOnly(req, code, reason, extra: extra);
    return SubscribeOutcome(statusCode: code, reason: reason, wire: bytes);
  }

  Uint8List _buildOk(
    SipRequest req, {
    required String toTag,
    required int expires,
    required String contact,
  }) {
    final sb = StringBuffer('SIP/2.0 200 OK\r\n');
    _copyHeader(sb, req, 'via', multi: true);
    _copyFrom(sb, req);
    _copyToWithTag(sb, req, toTag);
    _copyHeader(sb, req, 'call-id');
    _copyHeader(sb, req, 'cseq');
    sb
      ..write('Contact: ')
      ..write(contact)
      ..write('\r\n')
      ..write('Expires: ')
      ..write(expires)
      ..write('\r\n')
      ..write('Content-Length: 0\r\n\r\n');
    return Uint8List.fromList(utf8.encode(sb.toString()));
  }

  Uint8List _buildStatusOnly(
    SipRequest req,
    int code,
    String reason, {
    List<(String, String)> extra = const [],
  }) {
    final sb = StringBuffer('SIP/2.0 $code $reason\r\n');
    _copyHeader(sb, req, 'via', multi: true);
    _copyFrom(sb, req);
    _copyHeader(sb, req, 'to');
    _copyHeader(sb, req, 'call-id');
    _copyHeader(sb, req, 'cseq');
    for (final (name, value) in extra) {
      sb
        ..write(name)
        ..write(': ')
        ..write(value)
        ..write('\r\n');
    }
    sb.write('Content-Length: 0\r\n\r\n');
    return Uint8List.fromList(utf8.encode(sb.toString()));
  }

  static void _copyHeader(
    StringBuffer sb,
    SipRequest req,
    String name, {
    bool multi = false,
  }) {
    if (multi) {
      for (final h in req.headersOf(name)) {
        sb
          ..write(_titleCase(name))
          ..write(': ')
          ..write(h.value())
          ..write('\r\n');
      }
      return;
    }
    final h = req.firstHeader(name);
    if (h != null) {
      sb
        ..write(_titleCase(name))
        ..write(': ')
        ..write(h.value())
        ..write('\r\n');
    }
  }

  static void _copyFrom(StringBuffer sb, SipRequest req) {
    _copyHeader(sb, req, 'from');
  }

  static void _copyToWithTag(StringBuffer sb, SipRequest req, String toTag) {
    final h = req.firstHeader('to');
    if (h == null) return;
    final v = h.value();
    final hasTag = RegExp(r';\s*tag\s*=').hasMatch(v);
    sb
      ..write('To: ')
      ..write(v)
      ..write(hasTag ? '' : ';tag=$toTag')
      ..write('\r\n');
  }

  static String _titleCase(String s) => switch (s) {
    'via' => 'Via',
    'from' => 'From',
    'to' => 'To',
    'call-id' => 'Call-ID',
    'cseq' => 'CSeq',
    _ => s,
  };

  static int? _parseExpires(SipRequest req) {
    final h = req.firstHeader('expires');
    if (h == null) return null;
    return int.tryParse(h.value().trim());
  }

  static String _aorOf(NameAddr a) {
    // Strip user-info parameters; AOR is sip[s]:user@host (no port, no
    // URI parameters, per RFC 3261 §10.3 / §19.1.4).
    final u = a.uri;
    final user = u.user;
    final host = u.host.toLowerCase();
    final scheme = u.scheme.toLowerCase();
    return user == null ? '$scheme:$host' : '$scheme:$user@$host';
  }
}

final _toTagRandom = Random.secure();
String _defaultToTag() {
  final bytes = List<int>.generate(6, (_) => _toTagRandom.nextInt(256));
  return base64Url.encode(bytes).replaceAll('=', '');
}
