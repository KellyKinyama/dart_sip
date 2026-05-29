import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';

import 'event_header.dart';
import 'publication_store.dart';
import 'subscription.dart';

/// Outcome of a single inbound PUBLISH pass.
@immutable
final class PublishOutcome {
  const PublishOutcome({
    required this.statusCode,
    required this.reason,
    required this.wire,
    this.publication,
    this.previousPublication,
    this.removed = false,
  });

  final int statusCode;
  final String reason;
  final Uint8List wire;

  /// Stored publication after this PUBLISH. `null` for failures and
  /// for successful removals.
  final Publication? publication;

  /// The publication that was replaced or removed, if any. Useful
  /// for diffing state when fanning out NOTIFYs.
  final Publication? previousPublication;

  /// True when this PUBLISH carried `Expires: 0` + `SIP-If-Match`
  /// and the prior state was deleted.
  final bool removed;

  bool get isInitial =>
      publication != null && previousPublication == null && !removed;
  bool get isModify =>
      publication != null &&
      previousPublication != null &&
      previousPublication!.body != publication!.body;
  bool get isRefresh =>
      publication != null &&
      previousPublication != null &&
      previousPublication!.body == publication!.body;
}

/// RFC 3903 §6 Event State Compositor PUBLISH handler.
final class PublishHandler {
  PublishHandler({
    required this.registry,
    required this.store,
    DigestChallenger? authenticator,
    String authHeaderName = 'authorization',
    DateTime Function()? clock,
    String Function()? etagGenerator,
  }) : _auth = authenticator,
       _authHeader = authHeaderName,
       _clock = clock ?? DateTime.now,
       _etag = etagGenerator ?? _defaultEtag;

  final EventPackageRegistry registry;
  final PublicationStore store;
  final DigestChallenger? _auth;
  final String _authHeader;
  final DateTime Function() _clock;
  final String Function() _etag;

  Future<PublishOutcome> handle(SipRequest req) async {
    if (req.method != 'PUBLISH') {
      return _reject(
        req,
        405,
        'Method Not Allowed',
        extra: const [('Allow', 'PUBLISH')],
      );
    }
    if (_auth != null) {
      final v = await _auth.verifyRequest(req, headerName: _authHeader);
      if (v.result != AuthResult.ok) {
        final challenge = _auth.buildChallenge(
          stale: v.result == AuthResult.stale,
        );
        final isProxy = _authHeader == 'proxy-authorization';
        return _reject(
          req,
          isProxy ? 407 : 401,
          isProxy ? 'Proxy Authentication Required' : 'Unauthorized',
          extra: [
            (
              isProxy ? 'Proxy-Authenticate' : 'WWW-Authenticate',
              challenge.toString(),
            ),
          ],
        );
      }
    }
    final eventH = req.firstHeader('event');
    if (eventH == null) return _reject(req, 400, 'Missing Event Header');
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

    final NameAddr to;
    try {
      to = req.parseTo();
    } on SipParseError {
      return _reject(req, 400, 'Malformed To Header');
    }
    final resourceAor = _aorOf(to);

    final ifMatch = req.firstHeader('sip-if-match')?.value().trim();
    final body = req.bodyBytes();
    final hasBody = body.isNotEmpty;
    final contentType = req.firstHeader('content-type')?.value().trim();

    final requested = _parseExpires(req) ?? pkg.defaultExpires;
    final isRemove = ifMatch != null && requested == 0;
    if (!isRemove && requested != 0 && requested < pkg.minExpires) {
      return _reject(
        req,
        423,
        'Interval Too Brief',
        extra: [('Min-Expires', pkg.minExpires.toString())],
      );
    }

    // Validate Content-Type when body present.
    if (hasBody && (contentType == null || contentType.isEmpty)) {
      return _reject(req, 400, 'Body without Content-Type');
    }

    // No body and no If-Match -> nothing to publish. RFC 3903 §4.1
    // requires either an initial body or a refresh/remove against
    // an existing ETag.
    if (!hasBody && ifMatch == null) {
      return _reject(req, 400, 'Empty PUBLISH without SIP-If-Match');
    }

    // Validate any existing publication referenced by If-Match.
    Publication? previous;
    if (ifMatch != null) {
      previous = await store.getByEtag(eventPackage: pkg.name, etag: ifMatch);
      final now = _clock();
      if (previous == null || !previous.expiresAt.isAfter(now)) {
        previous = null;
        return _reject(req, 412, 'Conditional Request Failed');
      }
    }

    final now = _clock();
    final grantedExpires = requested > pkg.maxExpires
        ? pkg.maxExpires
        : requested;

    // ---- removal ----
    if (isRemove) {
      await store.removeByEtag(eventPackage: pkg.name, etag: ifMatch);
      return PublishOutcome(
        statusCode: 200,
        reason: 'OK',
        wire: _buildOk(req, etag: null, expires: 0),
        previousPublication: previous,
        removed: true,
      );
    }

    final newEtag = _etag();
    final Publication stored;
    if (hasBody) {
      // initial or modify
      stored = Publication(
        etag: newEtag,
        eventPackage: pkg.name,
        resourceAor: previous?.resourceAor ?? resourceAor,
        contentType: contentType!,
        body: Uint8List.fromList(body),
        expiresAt: now.add(Duration(seconds: grantedExpires)),
      );
    } else {
      // refresh — body stays, ETag rotates, expiresAt extends
      stored = previous!.copyWith(
        etag: newEtag,
        expiresAt: now.add(Duration(seconds: grantedExpires)),
      );
    }
    if (previous != null) {
      await store.removeByEtag(eventPackage: pkg.name, etag: previous.etag);
    }
    await store.put(stored);

    return PublishOutcome(
      statusCode: 200,
      reason: 'OK',
      wire: _buildOk(req, etag: newEtag, expires: grantedExpires),
      publication: stored,
      previousPublication: previous,
    );
  }

  PublishOutcome _reject(
    SipRequest req,
    int code,
    String reason, {
    List<(String, String)> extra = const [],
  }) => PublishOutcome(
    statusCode: code,
    reason: reason,
    wire: _buildStatusOnly(req, code, reason, extra: extra),
  );

  Uint8List _buildOk(
    SipRequest req, {
    required String? etag,
    required int expires,
  }) {
    final sb = StringBuffer('SIP/2.0 200 OK\r\n');
    _copyHeader(sb, req, 'via', multi: true);
    _copyHeader(sb, req, 'from');
    _copyHeader(sb, req, 'to');
    _copyHeader(sb, req, 'call-id');
    _copyHeader(sb, req, 'cseq');
    if (etag != null) {
      sb
        ..write('SIP-ETag: ')
        ..write(etag)
        ..write('\r\n');
    }
    sb
      ..write('Expires: ')
      ..write(expires)
      ..write('\r\n');
    sb.write('Content-Length: 0\r\n\r\n');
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
    _copyHeader(sb, req, 'from');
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
    final wire = switch (name) {
      'via' => 'Via',
      'from' => 'From',
      'to' => 'To',
      'call-id' => 'Call-ID',
      'cseq' => 'CSeq',
      _ => name,
    };
    if (multi) {
      for (final h in req.headersOf(name)) {
        sb
          ..write(wire)
          ..write(': ')
          ..write(h.value())
          ..write('\r\n');
      }
      return;
    }
    final h = req.firstHeader(name);
    if (h != null) {
      sb
        ..write(wire)
        ..write(': ')
        ..write(h.value())
        ..write('\r\n');
    }
  }

  static int? _parseExpires(SipRequest req) {
    final h = req.firstHeader('expires');
    if (h == null) return null;
    return int.tryParse(h.value().trim());
  }

  static String _aorOf(NameAddr a) {
    final u = a.uri;
    final user = u.user;
    final host = u.host.toLowerCase();
    final scheme = u.scheme.toLowerCase();
    return user == null ? '$scheme:$host' : '$scheme:$user@$host';
  }
}

final _etagRandom = Random.secure();
String _defaultEtag() {
  final bytes = List<int>.generate(8, (_) => _etagRandom.nextInt(256));
  return base64Url.encode(bytes).replaceAll('=', '');
}
