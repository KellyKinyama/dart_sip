// SIP proxy with media anchoring (topology-hiding B2BUA-style RTP relay).
//
// This example composes the existing StatelessProxy for RFC 3261 hop
// handling with a small AnchoringRouter that talks to an rtpengine_dart
// `media_proxy` daemon (see rtpengine repo, package rtpengine_dart, binary
// `bin/media_proxy.dart`) over its HTTP control API.
//
// Wire flow:
//
//   Caller ---INVITE(SDP)---> [SIP proxy] --INVITE(SDP')--> Callee
//                                 |
//                                 v
//                          [media_proxy]
//                                 ^
//                                 |
//   Caller <---200 OK(SDP')-- [SIP proxy] <--200 OK(SDP)--- Callee
//
// SDP' has c=/o= addresses and m= ports rewritten to the media_proxy's
// advertise address so the callee's real IP never appears in the SDP the
// caller sees, and vice versa. Media then flows Caller <-> media_proxy
// <-> Callee. On BYE, the proxy releases the anchor.
//
// Run:
//
//   # 1) Start the media proxy daemon (in the rtpengine repo):
//   dart run rtpengine_dart:media_proxy \
//     --advertise 203.0.113.10 --bind 0.0.0.0 \
//     --control 127.0.0.1:8086 --auth-token secret \
//     --port-min 30000 --port-max 30200
//
//   # 2) Start this SIP proxy:
//   dart run example/anchoring_proxy_server.dart \
//     --sip-port 5060 \
//     --media-proxy http://127.0.0.1:8086 \
//     --auth-token secret
//
// Softphones or sipp instances that INVITE through :5060 will have their
// media rewritten. Only plain RTP/RTCP is anchored — SRTP passes through
// unmodified (media_proxy doesn't handle it yet).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_transport/sip_transport.dart';

Future<void> main(List<String> args) async {
  final opts = _parseArgs(args);

  final transport = UdpSipTransport(
    bindAddress: InternetAddress.anyIPv4,
    bindPort: opts.sipPort,
  );
  await transport.start();
  stderr.writeln('SIP proxy on ${transport.localEndpoint}');
  stderr.writeln('anchoring via ${opts.mediaProxy}');

  transport.events.listen((e) => stderr.writeln('[event] $e'));

  final inner = StatelessProxy(localEndpoint: transport.localEndpoint);
  final anchoring = AnchoringRouter(
    inner: inner,
    mediaProxyBase: opts.mediaProxy,
    authToken: opts.authToken,
  );

  final runner = SipProxyRunner(
    transport: transport,
    router: anchoring,
    onDrop: (drop, msg) =>
        stderr.writeln('[drop] ${drop.reason} (from ${msg.source})'),
    onRouterError: (e, st) => stderr.writeln('[error] $e\n$st'),
  );
  await runner.start();

  final sigint = ProcessSignal.sigint.watch().listen((_) {});
  await sigint.asFuture<void>();
  await runner.stop();
  await transport.close();
  anchoring.close();
}

// ---------------------------------------------------------------------------
// Router
// ---------------------------------------------------------------------------

/// Wraps an inner [Router] (typically [StatelessProxy]) and rewrites the
/// SDP body of INVITE requests and 2xx-to-INVITE responses so that all
/// media flows through the configured `media_proxy` daemon. Also releases
/// the anchor on BYE / final failure to INVITE.
///
/// State kept per Call-ID:
///   - `offerRewritten`  : SDP for the callee (cached for INVITE retransmits)
///   - `answerRewritten` : SDP for the caller (cached for 200 OK retransmits)
///   - `fromTag`, `toTag`: for release
///
/// Failures:
///   - anchor/offer fails → reply 500 Server Internal Error to caller
///   - anchor/answer fails → drop the response (call will time out; better
///     than leaking the callee's real IP)
///
/// This example is deliberately minimal:
///   - Only INVITE / 200-to-INVITE / BYE / CANCEL / final-error-to-INVITE
///     are inspected. re-INVITE / UPDATE are not re-anchored (would need
///     the same treatment as INVITE, keyed on the same Call-ID).
///   - Only single-dialog calls (no forking) are supported.
///   - Only application/sdp bodies are rewritten.
final class AnchoringRouter implements Router {
  AnchoringRouter({
    required this.inner,
    required Uri mediaProxyBase,
    String? authToken,
  }) : _media = _MediaProxyClient(base: mediaProxyBase, authToken: authToken);

  final Router inner;
  final _MediaProxyClient _media;
  final SipParser _parser = const SipParser();
  final Map<String, _CallState> _calls = <String, _CallState>{};

  /// Release the HTTP client. Call on shutdown.
  void close() => _media.close();

  @override
  Future<List<RoutingAction>> route(InboundSipMessage message) async {
    final msg = message.message;
    return switch (msg) {
      SipRequest() => _routeRequest(message, msg),
      SipResponse() => _routeResponse(message, msg),
    };
  }

  // -------------------- requests --------------------

  Future<List<RoutingAction>> _routeRequest(
    InboundSipMessage inbound,
    SipRequest req,
  ) async {
    final method = req.method.toUpperCase();
    final callId = req.callId;
    if (callId == null) return inner.route(inbound);

    // Extract tags up-front (needed for both anchor and release).
    final fromTag = _tagOf(req, 'from');
    final toTag = _tagOf(req, 'to');

    switch (method) {
      case 'INVITE':
        // Only initial INVITE (no To-tag) is anchored here. re-INVITEs
        // arrive with a To-tag and would need offer/answer treatment
        // that mirrors the initial one — omitted for brevity.
        if (toTag != null) return inner.route(inbound);
        if (fromTag == null) return inner.route(inbound);
        return _anchorInvite(inbound, req, callId, fromTag);

      case 'BYE':
      case 'CANCEL':
        // Fire-and-forget release after we've decided how to forward.
        _scheduleRelease(callId, reason: method);
        return inner.route(inbound);

      default:
        return inner.route(inbound);
    }
  }

  Future<List<RoutingAction>> _anchorInvite(
    InboundSipMessage inbound,
    SipRequest req,
    String callId,
    String fromTag,
  ) async {
    final sdp = _sdpBody(req);
    if (sdp == null) return inner.route(inbound);

    // Deduplicate retransmits.
    final state = _calls.putIfAbsent(callId, _CallState.new);
    state.fromTag = fromTag;

    String rewritten;
    if (state.offerRewritten != null) {
      rewritten = state.offerRewritten!;
    } else {
      try {
        rewritten = await _media.anchorOffer(
          callId: callId,
          fromTag: fromTag,
          sdp: sdp,
        );
        state.offerRewritten = rewritten;
      } catch (e) {
        stderr.writeln('[anchor:offer] failed: $e');
        return [_reply500(inbound, req, 'media anchoring failed')];
      }
    }

    // Delegate to the inner router for Via/MF/next-hop, then swap the body.
    final actions = await inner.route(inbound);
    return _rewriteForwardBodies(actions, rewritten);
  }

  // -------------------- responses --------------------

  Future<List<RoutingAction>> _routeResponse(
    InboundSipMessage inbound,
    SipResponse resp,
  ) async {
    final callId = resp.callId;
    if (callId == null) return inner.route(inbound);

    // Which transaction is this a response to?
    String cseqMethod;
    try {
      cseqMethod = resp.parseCSeq().method.toUpperCase();
    } on SipParseError {
      return inner.route(inbound);
    }

    if (cseqMethod == 'INVITE') {
      final code = resp.statusCode;
      if (code >= 200 && code < 300) {
        return _anchorInviteAnswer(inbound, resp, callId);
      }
      if (code >= 300) {
        // Final failure: drop the anchor if we created one.
        _scheduleRelease(callId, reason: 'INVITE $code');
      }
    }
    return inner.route(inbound);
  }

  Future<List<RoutingAction>> _anchorInviteAnswer(
    InboundSipMessage inbound,
    SipResponse resp,
    String callId,
  ) async {
    final sdp = _sdpBody(resp);
    if (sdp == null) return inner.route(inbound);

    final state = _calls[callId];
    if (state == null || state.fromTag == null) {
      // We never saw the offer — nothing to correlate against.
      stderr.writeln(
        '[anchor:answer] no offer state for $callId, forwarding raw',
      );
      return inner.route(inbound);
    }
    final toTag = _tagOf(resp, 'to');
    if (toTag == null) return inner.route(inbound);
    state.toTag = toTag;

    String rewritten;
    if (state.answerRewritten != null) {
      rewritten = state.answerRewritten!;
    } else {
      try {
        rewritten = await _media.anchorAnswer(
          callId: callId,
          fromTag: state.fromTag!,
          toTag: toTag,
          sdp: sdp,
        );
        state.answerRewritten = rewritten;
      } catch (e) {
        stderr.writeln('[anchor:answer] failed: $e — dropping response');
        return [const DropAction('media anchoring failed on answer')];
      }
    }

    final actions = await inner.route(inbound);
    return _rewriteForwardBodies(actions, rewritten);
  }

  // -------------------- shared helpers --------------------

  /// Re-parses each [ForwardAction]'s wire bytes and swaps its body with
  /// [newSdp], recomputing Content-Length. Other action kinds pass through.
  List<RoutingAction> _rewriteForwardBodies(
    List<RoutingAction> actions,
    String newSdp,
  ) {
    final out = <RoutingAction>[];
    for (final a in actions) {
      if (a is ForwardAction) {
        try {
          final parsed = _parser.parse(a.bytes);
          final rebuilt = SipWireBuilder.from(parsed)
            ..replaceFirstHeader('content-type', 'application/sdp')
            ..setBody(utf8.encode(newSdp));
          out.add(
            ForwardAction(bytes: rebuilt.build(), destination: a.destination),
          );
        } catch (e) {
          stderr.writeln('[rewrite] failed to swap body: $e');
          out.add(a);
        }
      } else {
        out.add(a);
      }
    }
    return out;
  }

  void _scheduleRelease(String callId, {required String reason}) {
    final state = _calls.remove(callId);
    if (state == null || state.offerRewritten == null) return;
    // Best-effort; don't block the forwarding path.
    unawaited(
      _media.release(callId).catchError((Object e) {
        stderr.writeln('[anchor:release] $callId ($reason) failed: $e');
      }),
    );
  }

  ReplyAction _reply500(
    InboundSipMessage inbound,
    SipRequest req,
    String detail,
  ) {
    // Build a minimal 500 by copying essentials from the request.
    final via = req.headersOf('via').map((h) => h.value()).toList();
    final from = req.firstHeader('from')?.value() ?? '';
    final to = req.firstHeader('to')?.value() ?? '';
    final callId = req.callId ?? '';
    final cseq = req.firstHeader('cseq')?.value() ?? '';
    final buf = StringBuffer()
      ..write('SIP/2.0 500 ')
      ..write(detail)
      ..write('\r\n');
    for (final v in via) {
      buf.write('Via: ');
      buf.write(v);
      buf.write('\r\n');
    }
    buf.write('From: ');
    buf.write(from);
    buf.write('\r\nTo: ');
    buf.write(to);
    buf.write('\r\nCall-ID: ');
    buf.write(callId);
    buf.write('\r\nCSeq: ');
    buf.write(cseq);
    buf.write('\r\nContent-Length: 0\r\n\r\n');
    return ReplyAction(
      bytes: Uint8List.fromList(utf8.encode(buf.toString())),
      destination: inbound.source,
      statusCode: 500,
    );
  }

  static String? _tagOf(SipMessage msg, String header) {
    final raw = msg.firstHeader(header)?.value();
    if (raw == null) return null;
    try {
      return NameAddr.parse(raw).tag;
    } on SipParseError {
      return null;
    }
  }

  static String? _sdpBody(SipMessage msg) {
    if (msg.bodyLength == 0) return null;
    final ct = msg.firstHeader('content-type')?.value().toLowerCase() ?? '';
    if (!ct.contains('application/sdp')) return null;
    try {
      return utf8.decode(msg.bodyBytes());
    } catch (_) {
      return null;
    }
  }
}

// ---------------------------------------------------------------------------
// HTTP client for the media_proxy control API
// ---------------------------------------------------------------------------

final class _MediaProxyClient {
  _MediaProxyClient({required this.base, this.authToken});

  final Uri base;
  final String? authToken;
  final HttpClient _http = HttpClient();

  Future<String> anchorOffer({
    required String callId,
    required String fromTag,
    required String sdp,
  }) async {
    final body = jsonEncode({'callId': callId, 'fromTag': fromTag, 'sdp': sdp});
    final resp = await _post('/anchor/offer', body);
    return resp['rewrittenSdp'] as String;
  }

  Future<String> anchorAnswer({
    required String callId,
    required String fromTag,
    required String toTag,
    required String sdp,
  }) async {
    final body = jsonEncode({
      'callId': callId,
      'fromTag': fromTag,
      'toTag': toTag,
      'sdp': sdp,
    });
    final resp = await _post('/anchor/answer', body);
    return resp['rewrittenSdp'] as String;
  }

  Future<void> release(String callId) async {
    final uri = base.resolve('/calls/${Uri.encodeComponent(callId)}');
    final req = await _http.deleteUrl(uri);
    if (authToken != null) {
      req.headers.set('authorization', 'Bearer $authToken');
    }
    final resp = await req.close();
    await resp.drain<void>();
    if (resp.statusCode >= 300) {
      throw HttpException('DELETE /calls/$callId → ${resp.statusCode}');
    }
  }

  Future<Map<String, dynamic>> _post(String path, String body) async {
    final uri = base.resolve(path);
    final req = await _http.postUrl(uri);
    req.headers.contentType = ContentType.json;
    if (authToken != null) {
      req.headers.set('authorization', 'Bearer $authToken');
    }
    req.add(utf8.encode(body));
    final resp = await req.close();
    final text = await resp.transform(utf8.decoder).join();
    if (resp.statusCode >= 300) {
      throw HttpException('POST $path → ${resp.statusCode}: $text');
    }
    return jsonDecode(text) as Map<String, dynamic>;
  }

  void close() => _http.close(force: true);
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

final class _CallState {
  String? fromTag;
  String? toTag;
  String? offerRewritten;
  String? answerRewritten;
}

final class _Options {
  _Options({
    required this.sipPort,
    required this.mediaProxy,
    required this.authToken,
  });
  final int sipPort;
  final Uri mediaProxy;
  final String? authToken;
}

_Options _parseArgs(List<String> args) {
  var sipPort = 5060;
  var mediaProxy = Uri.parse('http://127.0.0.1:8086');
  String? authToken;
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    String next() {
      if (i + 1 >= args.length) {
        stderr.writeln('missing value for $a');
        exit(2);
      }
      return args[++i];
    }

    switch (a) {
      case '--sip-port':
        sipPort = int.parse(next());
      case '--media-proxy':
        mediaProxy = Uri.parse(next());
      case '--auth-token':
        authToken = next();
      case '-h' || '--help':
        stdout.writeln(
          'usage: anchoring_proxy_server.dart '
          '[--sip-port N] [--media-proxy URL] [--auth-token T]',
        );
        exit(0);
      default:
        stderr.writeln('unknown flag: $a');
        exit(2);
    }
  }
  return _Options(
    sipPort: sipPort,
    mediaProxy: mediaProxy,
    authToken: authToken,
  );
}
