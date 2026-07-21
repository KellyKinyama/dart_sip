// Unified SIP trunk proxy: media anchoring + header/SDP scrubbing.
//
// Merges the functions of two earlier examples:
//
//   * pbx_provider_scrub_trunk.dart
//       - StatefulProxy on TransactionManager (retransmits, timeouts,
//         408/503 synthesis, Record-Route, rport/received stamping)
//       - Source-based routing between an Alcatel PBX and a SIP provider
//       - Per-direction header blocklist scrubbing
//       - SDP attribute blocklist (RFC 3312 preconditions, 3GPP vendor
//         attributes, ...)
//       - Route: stripping (both directions)
//       - Supported / Require token filtering
//
//   * anchoring_proxy_server.dart
//       - Media anchoring via the rtpengine_dart media_proxy HTTP daemon
//       - anchorOffer on inbound INVITE, anchorAnswer on outbound 200-OK
//       - release on BYE / CANCEL / final failure to INVITE
//       - Per-Call-ID rewrite cache for retransmit idempotency
//
// Wire flow:
//
//   PBX <----UDP----> [ this proxy ] <----UDP----> Provider
//                            |
//                            | HTTP control (anchor/offer,
//                            |               anchor/answer,
//                            v               DELETE /calls/{id})
//                    +--------------+
//                    |  media_proxy |   (rtpengine_dart daemon)
//                    +--------------+
//
// SDP is rewritten twice per call: once on the inbound INVITE (offer)
// and once on the outbound 200 OK (answer). Neither endpoint ever sees
// the other's real IP; media flows PBX <-> media_proxy <-> provider.
//
// Run:
//
//   # 1) Start the media proxy daemon (in the rtpengine repo):
//   dart run rtpengine_dart:media_proxy \
//     --advertise 10.13.96.1 --bind 0.0.0.0 \
//     --control 127.0.0.1:8086 --auth-token secret \
//     --port-min 30000 --port-max 40000
//
//   # 2) Start this proxy:
//   dart run packages/sip_proxy/example/pbx_provider_anchor_trunk.dart \
//     [--bind 0.0.0.0:5060] \
//     [--advertise 10.13.96.1:5060] \
//     [--pbx 10.1.8.222:5060] \
//     [--provider 10.13.96.10:5060] \
//     [--media-proxy http://127.0.0.1:8086] \
//     [--auth-token secret]

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';

// ---------------------------------------------------------------------------
// Scrubbing configuration
// ---------------------------------------------------------------------------

/// Header names (canonical lower-case) stripped from requests heading
/// TOWARDS the PBX. Legacy Alcatel builds don't like these.
const _stripToPbx = <String>{
  'p-access-network-info',
  'p-asserted-identity',
  'p-preferred-identity',
  'p-early-media',
  'p-charging-vector',
  'p-charging-function-addresses',
  'p-visited-network-id',
  'session-expires',
  'min-se',
  'history-info',
  'reason',
  'privacy',
  'diversion',
};

/// Header names stripped from requests heading TOWARDS the provider.
/// Empty by default — providers are usually tolerant.
const _stripToProvider = <String>{
  // add here if the provider trips on something the PBX emits
};

/// Tokens filtered from `Supported:` / `Require:` on requests heading
/// TOWARDS the PBX.
const _pbxDropSupportedTokens = <String>{
  '100rel',
  'timer',
  'histinfo',
  'precondition',
};

/// SDP `a=<name>[:<params>]` attribute names dropped in EITHER direction.
/// RFC 3312 preconditions + Huawei/3GPP vendor attributes.
const _sdpAttrBlocklist = <String>{
  'curr', // RFC 3312
  'des', // RFC 3312
  'conf', // RFC 3312
  '3gOoBTC', // Huawei/3GPP vendor
};

// ---------------------------------------------------------------------------
// Zone-scoped inbound source (for source-based next-hop resolution)
// ---------------------------------------------------------------------------

final Object _srcZoneKey = Object();

Endpoint? _currentSource() => Zone.current[_srcZoneKey] as Endpoint?;

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

Future<void> main(List<String> argv) async {
  final args = _parseArgs(argv);

  final transport = UdpSipTransport(
    bindAddress: InternetAddress(args.bindHost),
    bindPort: args.bindPort,
  );
  await transport.start();

  final advertised = Endpoint(
    address: InternetAddress(args.advertiseHost ?? args.bindHost),
    port: args.advertisePort ?? args.bindPort,
    protocol: TransportProtocol.udp,
  );
  final pbx = Endpoint(
    address: InternetAddress(args.pbxHost),
    port: args.pbxPort,
    protocol: TransportProtocol.udp,
  );
  final provider = Endpoint(
    address: InternetAddress(args.providerHost),
    port: args.providerPort,
    protocol: TransportProtocol.udp,
  );

  final anchor = _AnchorSupervisor(
    media: _MediaProxyClient(base: args.mediaProxy, authToken: args.authToken),
  );

  stderr
    ..writeln('[trunk] bind:       ${transport.localEndpoint}')
    ..writeln('[trunk] advertise:  $advertised')
    ..writeln('[trunk] pbx:        $pbx')
    ..writeln('[trunk] provider:   $provider')
    ..writeln('[trunk] mediaProxy: ${args.mediaProxy}')
    ..writeln('[trunk] strip -> pbx:      ${_stripToPbx.join(", ")}')
    ..writeln('[trunk] strip -> provider: ${_stripToProvider.join(", ")}')
    ..writeln('[trunk] sdp attr blocklist: ${_sdpAttrBlocklist.join(", ")}');

  transport.events.listen((e) => stderr.writeln('[transport] $e'));

  // The TransactionManager's send callback is our outbound intercept
  // point: every wire message the proxy emits (forwarded requests,
  // relayed responses, retransmits) passes through here. We anchor
  // 200-OK-to-INVITE bodies here because their bytes are only realised
  // at send time, after StatefulProxy has popped its Via and rebuilt
  // the response.
  final txMgr = TransactionManager(
    scheduler: const SystemScheduler(),
    send: (bytes, dest) async {
      final mutated = await anchor.maybeRewriteOutbound(bytes);
      await transport.send(mutated, dest);
    },
  );

  final proxy = StatefulProxy(
    localEndpoint: advertised,
    transactionManager: txMgr,
    recordRoute: true, // keep in-dialog traffic on the same path
    stampNat: true, // received= + rport= per RFC 3581
    onDrop: (reason, msg) =>
        stderr.writeln('[drop] $reason  (from ${msg.source})'),
    resolveRequestUri: (SipUri _) async {
      final src = _currentSource();
      if (src == null) return null;
      final addr = src.address.address;
      if (addr == pbx.address.address) return provider;
      if (addr == provider.address.address) return pbx;
      return null;
    },
  );

  const parser = SipParser();

  final sub = transport.incoming.listen((inbound) {
    final srcAddr = inbound.source.address.address;
    final isFromPbx = srcAddr == pbx.address.address;
    final isFromProvider = srcAddr == provider.address.address;
    if (!isFromPbx && !isFromProvider) {
      stderr.writeln('[acl] refusing traffic from ${inbound.source}');
      return;
    }

    // Fire-and-forget so listener stays responsive.
    unawaited(
      _processInbound(
        inbound: inbound,
        isFromPbx: isFromPbx,
        parser: parser,
        anchor: anchor,
        proxy: proxy,
        transport: transport,
      ),
    );
  });

  stderr.writeln('[trunk] ready. Ctrl-C to stop.');
  await ProcessSignal.sigint.watch().first;
  stderr.writeln('[trunk] shutting down');
  await sub.cancel();
  await anchor.shutdown();
  await txMgr.shutdown();
  await transport.close();
}

// ---------------------------------------------------------------------------
// Per-inbound-message pipeline
// ---------------------------------------------------------------------------

Future<void> _processInbound({
  required InboundSipMessage inbound,
  required bool isFromPbx,
  required SipParser parser,
  required _AnchorSupervisor anchor,
  required StatefulProxy proxy,
  required SipTransport transport,
}) async {
  final message = inbound.message;

  // Responses: schedule anchor release on final failure to INVITE.
  // Body isn't rewritten here — 2xx-to-INVITE is rewritten on the
  // outbound path so the same rewritten SDP survives response
  // retransmits.
  if (message is SipResponse) {
    try {
      final cseq = message.parseCSeq();
      if (cseq.method.toUpperCase() == 'INVITE' &&
          message.statusCode >= 300 &&
          message.callId != null) {
        anchor.scheduleRelease(
          message.callId!,
          reason: 'INVITE ${message.statusCode}',
        );
      }
    } on SipParseError {
      // Malformed CSeq — let StatefulProxy handle/drop it.
    }
    _dispatch(inbound, inbound, proxy);
    return;
  }

  // Requests: scrub headers/SDP; anchor offer on initial INVITE;
  // release on BYE / CANCEL.
  final request = message as SipRequest;

  // Scrub first — the scrubbed body is what we then feed to the anchor,
  // so any RFC 3312 preconditions we removed don't leak into the leg
  // the callee sees.
  final scrubbed = _scrubRequest(request, toPbx: !isFromPbx, parser: parser);
  var effectiveRequest = scrubbed ?? request;

  // Release-on-BYE / CANCEL happens regardless of anchoring outcome.
  final method = effectiveRequest.method.toUpperCase();
  final callId = effectiveRequest.callId;
  if (callId != null && (method == 'BYE' || method == 'CANCEL')) {
    anchor.scheduleRelease(callId, reason: method);
  }

  // Anchor the offer if this is an initial INVITE carrying SDP.
  if (method == 'INVITE' && callId != null) {
    final fromTag = _tagOf(effectiveRequest, 'from');
    final toTag = _tagOf(effectiveRequest, 'to');
    if (fromTag != null && toTag == null) {
      final sdp = _sdpBody(effectiveRequest);
      if (sdp != null) {
        final rewritten = await anchor.anchorOffer(
          callId: callId,
          fromTag: fromTag,
          sdp: sdp,
        );
        if (rewritten != null) {
          final builder = SipWireBuilder.from(effectiveRequest)
            ..replaceFirstHeader('content-type', 'application/sdp')
            ..setBody(utf8.encode(rewritten));
          try {
            effectiveRequest = parser.parse(builder.build()) as SipRequest;
          } on SipParseError catch (e) {
            stderr.writeln(
              '[anchor:offer] re-parse failed: $e — forwarding un-anchored',
            );
          }
        } else {
          // anchorOffer failed: refuse this INVITE upstream. Better to
          // fail loudly than leak the caller's IP to the callee.
          await _reply500(inbound, effectiveRequest, transport);
          return;
        }
      }
    }
  }

  final effective = identical(effectiveRequest, message)
      ? inbound
      : InboundSipMessage(
          message: effectiveRequest,
          source: inbound.source,
          local: inbound.local,
          receivedAt: inbound.receivedAt,
        );
  _dispatch(inbound, effective, proxy);
}

void _dispatch(
  InboundSipMessage original,
  InboundSipMessage effective,
  StatefulProxy proxy,
) {
  runZoned(() {
    proxy.handleInbound(effective).catchError((Object e, StackTrace st) {
      stderr.writeln('[proxy-error] $e\n$st');
    });
  }, zoneValues: {_srcZoneKey: original.source});
}

/// Fabricate a 500 response and send it through [transport] directly.
/// Used when anchoring fails on the initial INVITE — we cannot forward
/// the un-anchored request but must not silently drop it either.
Future<void> _reply500(
  InboundSipMessage inbound,
  SipRequest req,
  SipTransport transport,
) async {
  final via = req.headersOf('via').map((h) => h.value()).toList();
  final from = req.firstHeader('from')?.value() ?? '';
  final to = req.firstHeader('to')?.value() ?? '';
  final callId = req.callId ?? '';
  final cseq = req.firstHeader('cseq')?.value() ?? '';
  final buf = StringBuffer('SIP/2.0 500 media anchoring failed\r\n');
  for (final v in via) {
    buf.write('Via: ');
    buf.write(v);
    buf.write('\r\n');
  }
  buf
    ..write('From: ')
    ..write(from)
    ..write('\r\nTo: ')
    ..write(to)
    ..write('\r\nCall-ID: ')
    ..write(callId)
    ..write('\r\nCSeq: ')
    ..write(cseq)
    ..write('\r\nContent-Length: 0\r\n\r\n');
  try {
    await transport.send(
      Uint8List.fromList(utf8.encode(buf.toString())),
      inbound.source,
    );
  } catch (e) {
    stderr.writeln('[reply500] send failed: $e');
  }
}

// ---------------------------------------------------------------------------
// Anchor supervisor
// ---------------------------------------------------------------------------

/// Per-Call-ID anchoring state and the outbound-path body-rewrite hook.
final class _AnchorSupervisor {
  _AnchorSupervisor({required this.media});

  final _MediaProxyClient media;
  final SipParser _parser = const SipParser();
  final Map<String, _CallState> _calls = <String, _CallState>{};

  /// Anchor the offer for [callId] if not already anchored. Returns the
  /// rewritten SDP, or `null` on failure. Cached per `(callId, fromTag)`
  /// so INVITE retransmits are cheap.
  Future<String?> anchorOffer({
    required String callId,
    required String fromTag,
    required String sdp,
  }) async {
    final state = _calls.putIfAbsent(callId, _CallState.new);
    state.fromTag = fromTag;
    if (state.offerRewritten != null) return state.offerRewritten;
    try {
      final rewritten = await media.anchorOffer(
        callId: callId,
        fromTag: fromTag,
        sdp: sdp,
      );
      state.offerRewritten = rewritten;
      return rewritten;
    } catch (e) {
      stderr.writeln('[anchor:offer] $callId failed: $e');
      // Wipe state so a retry from the client can start clean.
      _calls.remove(callId);
      return null;
    }
  }

  /// Outbound intercept — parses each wire message the proxy sends. If
  /// it is a 2xx-to-INVITE with SDP, rewrites the body via
  /// anchorAnswer and returns the mutated bytes. Otherwise (or on any
  /// failure) returns the original bytes so retransmit / non-INVITE
  /// traffic passes through untouched.
  Future<Uint8List> maybeRewriteOutbound(Uint8List bytes) async {
    final SipMessage msg;
    try {
      msg = _parser.parse(bytes);
    } on SipParseError {
      return bytes;
    }
    if (msg is! SipResponse) return bytes;
    if (msg.statusCode < 200 || msg.statusCode >= 300) return bytes;
    String cseqMethod;
    try {
      cseqMethod = msg.parseCSeq().method.toUpperCase();
    } on SipParseError {
      return bytes;
    }
    if (cseqMethod != 'INVITE') return bytes;

    final callId = msg.callId;
    if (callId == null) return bytes;
    final state = _calls[callId];
    if (state == null || state.fromTag == null) return bytes;

    final toTag = _tagOf(msg, 'to');
    if (toTag == null) return bytes;
    state.toTag = toTag;

    final sdp = _sdpBody(msg);
    if (sdp == null) return bytes;

    final String rewritten;
    if (state.answerRewritten != null) {
      rewritten = state.answerRewritten!;
    } else {
      try {
        rewritten = await media.anchorAnswer(
          callId: callId,
          fromTag: state.fromTag!,
          toTag: toTag,
          sdp: sdp,
        );
        state.answerRewritten = rewritten;
      } catch (e) {
        stderr.writeln(
          '[anchor:answer] $callId failed: $e — forwarding un-anchored',
        );
        // We deliberately DO forward the raw response in this case; the
        // alternative is dropping a 200 OK, which would fail the call
        // outright. Operators can tighten this to a drop if strict
        // topology hiding is required.
        return bytes;
      }
    }

    final builder = SipWireBuilder.from(msg)
      ..replaceFirstHeader('content-type', 'application/sdp')
      ..setBody(utf8.encode(rewritten));
    return builder.build();
  }

  void scheduleRelease(String callId, {required String reason}) {
    final state = _calls.remove(callId);
    if (state == null || state.offerRewritten == null) return;
    unawaited(
      media.release(callId).catchError((Object e) {
        stderr.writeln('[anchor:release] $callId ($reason) failed: $e');
      }),
    );
  }

  Future<void> shutdown() async {
    // Best-effort release of any still-anchored calls, then close HTTP.
    final ids = _calls.keys.toList();
    _calls.clear();
    for (final id in ids) {
      try {
        await media.release(id);
      } catch (e) {
        stderr.writeln('[anchor:shutdown] release $id failed: $e');
      }
    }
    media.close();
  }
}

final class _CallState {
  String? fromTag;
  String? toTag;
  String? offerRewritten;
  String? answerRewritten;
}

// ---------------------------------------------------------------------------
// Request scrubber (headers, Route:, Supported/Require tokens, SDP attrs)
// ---------------------------------------------------------------------------

SipRequest? _scrubRequest(
  SipRequest req, {
  required bool toPbx,
  required SipParser parser,
}) {
  final builder = SipWireBuilder.from(req);
  var changed = false;

  // Route: always strip. Both peers are direct neighbors; Record-Route
  // (enabled on the StatefulProxy) still puts US in the response path.
  while (builder.removeFirstHeader('route')) {
    changed = true;
  }

  // Directional header blocklist.
  final blocklist = toPbx ? _stripToPbx : _stripToProvider;
  for (final name in blocklist) {
    while (builder.removeFirstHeader(name)) {
      changed = true;
    }
  }

  // Supported / Require token filtering (only PBX-bound).
  if (toPbx) {
    for (final headerName in const ['supported', 'require']) {
      final h = req.firstHeader(headerName);
      if (h == null) continue;
      final cleaned = _filterCsvTokens(
        h.value(),
        drop: _pbxDropSupportedTokens,
      );
      if (cleaned == null) {
        if (builder.removeFirstHeader(headerName)) changed = true;
      } else if (cleaned != h.value().trim()) {
        builder.replaceFirstHeader(headerName, cleaned);
        changed = true;
      }
    }
  }

  // SDP body scrub.
  final ct = req.firstHeader('content-type')?.value().toLowerCase() ?? '';
  if (ct.startsWith('application/sdp') && req.bodyLength > 0) {
    final scrubbed = _scrubSdp(req.bodyBytes());
    if (scrubbed != null) {
      builder.setBody(scrubbed);
      changed = true;
    }
  }

  if (!changed) return null;

  try {
    return parser.parse(builder.build()) as SipRequest;
  } on SipParseError catch (e) {
    stderr.writeln('[scrub] re-parse failed: $e — forwarding original');
    return null;
  }
}

/// Filter a comma-separated header value; drop any tokens whose
/// lower-cased form appears in [drop]. Returns `null` when nothing
/// survives.
String? _filterCsvTokens(String value, {required Set<String> drop}) {
  final kept = <String>[];
  for (final t in value.split(',')) {
    final trimmed = t.trim();
    if (trimmed.isEmpty) continue;
    if (drop.contains(trimmed.toLowerCase())) continue;
    kept.add(trimmed);
  }
  return kept.isEmpty ? null : kept.join(', ');
}

/// Drop `a=<name>[:<params>]` lines whose attribute name is in the
/// blocklist. Preserves the original CRLF / LF line style. Returns
/// `null` when nothing changed.
Uint8List? _scrubSdp(Uint8List body) {
  final text = utf8.decode(body, allowMalformed: true);
  final usesCrlf = text.contains('\r\n');
  final eol = usesCrlf ? '\r\n' : '\n';
  final lines = usesCrlf ? text.split('\r\n') : text.split('\n');

  final kept = <String>[];
  var changed = false;
  for (final line in lines) {
    if (line.startsWith('a=')) {
      final rest = line.substring(2);
      final colon = rest.indexOf(':');
      final attrName = colon < 0 ? rest : rest.substring(0, colon);
      if (_sdpAttrBlocklist.contains(attrName)) {
        changed = true;
        continue;
      }
    }
    kept.add(line);
  }
  return changed ? Uint8List.fromList(utf8.encode(kept.join(eol))) : null;
}

// ---------------------------------------------------------------------------
// Small SIP helpers
// ---------------------------------------------------------------------------

String? _tagOf(SipMessage msg, String header) {
  final raw = msg.firstHeader(header)?.value();
  if (raw == null) return null;
  try {
    return NameAddr.parse(raw).tag;
  } on SipParseError {
    return null;
  }
}

String? _sdpBody(SipMessage msg) {
  if (msg.bodyLength == 0) return null;
  final ct = msg.firstHeader('content-type')?.value().toLowerCase() ?? '';
  if (!ct.contains('application/sdp')) return null;
  try {
    return utf8.decode(msg.bodyBytes());
  } catch (_) {
    return null;
  }
}

// ---------------------------------------------------------------------------
// Media proxy HTTP client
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
// CLI arg parsing
// ---------------------------------------------------------------------------

class _Args {
  _Args({
    required this.bindHost,
    required this.bindPort,
    required this.advertiseHost,
    required this.advertisePort,
    required this.pbxHost,
    required this.pbxPort,
    required this.providerHost,
    required this.providerPort,
    required this.mediaProxy,
    required this.authToken,
  });

  final String bindHost;
  final int bindPort;
  final String? advertiseHost;
  final int? advertisePort;
  final String pbxHost;
  final int pbxPort;
  final String providerHost;
  final int providerPort;
  final Uri mediaProxy;
  final String? authToken;
}

_Args _parseArgs(List<String> argv) {
  var bindHost = '0.0.0.0';
  var bindPort = 5060;
  String? advertiseHost;
  int? advertisePort;
  var pbxHost = '10.1.8.222';
  var pbxPort = 5060;
  var providerHost = '10.13.96.10';
  var providerPort = 5060;
  var mediaProxy = Uri.parse('http://127.0.0.1:8086');
  String? authToken;

  for (var i = 0; i < argv.length; i++) {
    final a = argv[i];
    String take() {
      if (i + 1 >= argv.length) {
        stderr.writeln('missing value for $a');
        exit(64);
      }
      return argv[++i];
    }

    switch (a) {
      case '--bind':
        final hp = _splitHostPort(take(), 5060);
        bindHost = hp.host;
        bindPort = hp.port;
      case '--advertise':
        final hp = _splitHostPort(take(), 5060);
        advertiseHost = hp.host;
        advertisePort = hp.port;
      case '--pbx':
        final hp = _splitHostPort(take(), 5060);
        pbxHost = hp.host;
        pbxPort = hp.port;
      case '--provider':
        final hp = _splitHostPort(take(), 5060);
        providerHost = hp.host;
        providerPort = hp.port;
      case '--media-proxy':
        mediaProxy = Uri.parse(take());
      case '--auth-token':
        authToken = take();
      case '-h' || '--help':
        stdout.writeln(_help);
        exit(0);
      default:
        stderr.writeln('unknown arg: $a');
        stderr.writeln(_help);
        exit(64);
    }
  }

  return _Args(
    bindHost: bindHost,
    bindPort: bindPort,
    advertiseHost: advertiseHost,
    advertisePort: advertisePort,
    pbxHost: pbxHost,
    pbxPort: pbxPort,
    providerHost: providerHost,
    providerPort: providerPort,
    mediaProxy: mediaProxy,
    authToken: authToken,
  );
}

({String host, int port}) _splitHostPort(String s, int defaultPort) {
  final i = s.lastIndexOf(':');
  if (i < 0) return (host: s, port: defaultPort);
  final host = s.substring(0, i);
  final port = int.tryParse(s.substring(i + 1));
  if (port == null) {
    stderr.writeln('bad port in "$s"');
    exit(64);
  }
  return (host: host, port: port);
}

const _help = '''
Usage:
  dart run packages/sip_proxy/example/pbx_provider_anchor_trunk.dart [options]

Signalling:
  --bind HOST:PORT       Local bind address       (default 0.0.0.0:5060)
  --advertise HOST:PORT  Via / Record-Route addr  (default = --bind)
  --pbx HOST:PORT        PBX peer                 (default 10.1.8.222:5060)
  --provider HOST:PORT   Provider peer            (default 10.13.96.10:5060)

Media anchoring:
  --media-proxy URL      rtpengine_dart media_proxy control URL
                         (default http://127.0.0.1:8086)
  --auth-token TOKEN     Bearer token for the media proxy control API

Misc:
  -h, --help             Show this message

Scrubbing (built in, both directions unless noted):
  * Route: (all occurrences, both directions)
  * P-Access-Network-Info, P-Asserted-Identity, P-Preferred-Identity,
    P-Early-Media, P-Charging-Vector, P-Charging-Function-Addresses,
    P-Visited-Network-ID, Session-Expires, Min-SE, History-Info,
    Reason, Privacy, Diversion   (only on requests heading to the PBX)
  * "100rel", "timer", "histinfo", "precondition" tokens from
    Supported / Require           (only on requests heading to the PBX)
  * SDP attributes: a=curr, a=des, a=conf, a=3gOoBTC   (both directions)

Anchoring:
  * INVITE bodies are rewritten via POST /anchor/offer before forwarding.
  * 2xx-to-INVITE bodies are rewritten via POST /anchor/answer on the
    outbound path, so response retransmits are cheap and idempotent.
  * BYE / CANCEL / final failure to INVITE triggers DELETE /calls/{id}.
''';
