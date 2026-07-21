// Multi-provider SIP trunk proxy: media anchoring + per-direction
// header/SDP scrubbing + prefix-based provider selection.
//
// Same functions as `pbx_provider_anchor_trunk.dart` (single provider),
// but the provider side is a **fleet** — up to N SIP peers, each with
// its own E.164 dial-plan prefix(es). Outbound calls from the PBX are
// steered to the correct provider by longest-prefix match on the
// Request-URI user; inbound calls from any known provider go to the
// single PBX.
//
// Topology:
//
//                                                +---> provider A  (prefixes: +260)
//                                                |
//                    +--------------------+      +---> provider B  (prefixes: +260)   <- redundant
//   PBX <---UDP----> |  this proxy        | <----+---> provider C  (prefixes: +27)
//                    |  bind: 5060        |      +---> provider D  (prefixes: +264)
//                    +--------------------+      +---> provider E  (prefixes: +267)
//                             |                  +---> provider F  (prefixes: *)     <- catch-all
//                             | HTTP control
//                             v
//                    +--------------+
//                    |  media_proxy |  (rtpengine_dart daemon; single shared instance)
//                    +--------------+
//
// Routing rules:
//
//   src == PBX
//     -> pick provider whose prefix list has the longest match against
//        the Request-URI user (E.164, "+" prefix). If nothing matches,
//        fall back to the provider tagged with "*". If no fallback,
//        StatefulProxy synthesises the upstream error (404 / 502).
//
//   src ∈ providers
//     -> forward to PBX.
//
//   src ∉ {PBX, any provider}
//     -> refused at the ACL (logged, not forwarded).
//
// Media anchoring, header/SDP scrubbing, retransmit handling, release
// semantics are identical to the single-provider trunk. See
// `pbx_provider_anchor_trunk.dart` for the annotated details of those
// pieces.
//
// Run:
//
//   # 1) Start the media proxy daemon (in the rtpengine repo):
//   dart run rtpengine_dart:media_proxy \
//     --advertise 10.13.96.1 --bind 0.0.0.0 \
//     --control 127.0.0.1:8086 --auth-token secret \
//     --port-min 30000 --port-max 40000
//
//   # 2) Start this proxy (built-in demo config: 6 providers):
//   dart run packages/sip_proxy/example/pbx_multi_provider_anchor_trunk.dart
//
//   # 3) Or with a real config file:
//   dart run packages/sip_proxy/example/pbx_multi_provider_anchor_trunk.dart \
//     --config providers.json
//
// See `--help` for the full flag list and JSON schema.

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

const _stripToProvider = <String>{
  // add here if any provider trips on something the PBX emits
};

const _pbxDropSupportedTokens = <String>{
  '100rel',
  'timer',
  'histinfo',
  'precondition',
};

const _sdpAttrBlocklist = <String>{
  'curr', // RFC 3312
  'des', // RFC 3312
  'conf', // RFC 3312
  '3gOoBTC', // Huawei/3GPP vendor
};

// ---------------------------------------------------------------------------
// Zone-scoped inbound source
// ---------------------------------------------------------------------------

final Object _srcZoneKey = Object();

Endpoint? _currentSource() => Zone.current[_srcZoneKey] as Endpoint?;

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

class _Provider {
  _Provider({
    required this.name,
    required this.endpoint,
    required this.prefixes,
  });

  final String name;
  final Endpoint endpoint;

  /// E.164-style prefixes this provider serves. `"*"` = catch-all
  /// fallback (used only when no explicit prefix matched).
  final List<String> prefixes;

  @override
  String toString() =>
      '$name(${endpoint.address.address}:${endpoint.port}, '
      'prefixes=${prefixes.join(",")})';
}

class _Config {
  _Config({
    required this.bind,
    required this.advertise,
    required this.pbx,
    required this.providers,
    required this.mediaProxyUrl,
    required this.mediaAuthToken,
  });

  final Endpoint bind;
  final Endpoint advertise;
  final Endpoint pbx;
  final List<_Provider> providers;
  final Uri mediaProxyUrl;
  final String? mediaAuthToken;
}

// ---------------------------------------------------------------------------
// Router (prefix-based provider selection)
// ---------------------------------------------------------------------------

final class _RouteTable {
  _RouteTable({required this.pbx, required List<_Provider> providers})
    : providers = List.unmodifiable(providers),
      _providersBySourceIp = <String, _Provider>{
        for (final p in providers) p.endpoint.address.address: p,
      };

  final Endpoint pbx;
  final List<_Provider> providers;
  final Map<String, _Provider> _providersBySourceIp;

  bool isFromPbx(Endpoint src) => src.address.address == pbx.address.address;
  _Provider? providerFromSource(Endpoint src) =>
      _providersBySourceIp[src.address.address];

  /// Return the next-hop [Endpoint] for a Request-URI that arrived
  /// from the given [src] Endpoint. `null` when the source is unknown
  /// or no provider matches.
  Endpoint? resolve(SipUri target, Endpoint src) {
    // From any provider -> PBX.
    if (providerFromSource(src) != null) return pbx;

    // From the PBX -> a provider by prefix.
    if (isFromPbx(src)) {
      final provider = _selectProvider(target.user ?? '');
      return provider?.endpoint;
    }

    return null;
  }

  /// Longest-prefix match on the E.164-normalised user. `"00xxx"` is
  /// normalised to `"+xxx"` before matching, so both forms work.
  _Provider? _selectProvider(String rawUser) {
    final user = _normaliseE164(rawUser);
    _Provider? best;
    var bestLen = -1;
    _Provider? fallback;
    for (final p in providers) {
      for (final prefix in p.prefixes) {
        if (prefix == '*') {
          fallback ??= p;
          continue;
        }
        if (user.startsWith(prefix) && prefix.length > bestLen) {
          bestLen = prefix.length;
          best = p;
        }
      }
    }
    return best ?? fallback;
  }

  static String _normaliseE164(String user) {
    if (user.startsWith('+')) return user;
    if (user.startsWith('00')) return '+${user.substring(2)}';
    return user;
  }
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

Future<void> main(List<String> argv) async {
  final _Config config;
  try {
    config = await _loadConfig(argv);
  } on _CliError catch (e) {
    stderr.writeln(e.message);
    stderr.writeln(_help);
    exit(64);
  }

  final transport = UdpSipTransport(
    bindAddress: config.bind.address,
    bindPort: config.bind.port,
  );
  await transport.start();

  final routes = _RouteTable(pbx: config.pbx, providers: config.providers);
  final anchor = _AnchorSupervisor(
    media: _MediaProxyClient(
      base: config.mediaProxyUrl,
      authToken: config.mediaAuthToken,
    ),
  );

  stderr
    ..writeln('[trunk] bind:       ${transport.localEndpoint}')
    ..writeln('[trunk] advertise:  ${config.advertise}')
    ..writeln('[trunk] pbx:        ${config.pbx}')
    ..writeln('[trunk] mediaProxy: ${config.mediaProxyUrl}')
    ..writeln('[trunk] providers:');
  for (final p in config.providers) {
    stderr.writeln('           - $p');
  }
  stderr
    ..writeln('[trunk] strip -> pbx:      ${_stripToPbx.join(", ")}')
    ..writeln('[trunk] strip -> provider: ${_stripToProvider.join(", ")}')
    ..writeln('[trunk] sdp attr blocklist: ${_sdpAttrBlocklist.join(", ")}');

  transport.events.listen((e) => stderr.writeln('[transport] $e'));

  final txMgr = TransactionManager(
    scheduler: const SystemScheduler(),
    send: (bytes, dest) async {
      final mutated = await anchor.maybeRewriteOutbound(bytes);
      await transport.send(mutated, dest);
    },
  );

  final proxy = StatefulProxy(
    localEndpoint: config.advertise,
    transactionManager: txMgr,
    recordRoute: true,
    stampNat: true,
    onDrop: (reason, msg) =>
        stderr.writeln('[drop] $reason  (from ${msg.source})'),
    resolveRequestUri: (SipUri target) async {
      final src = _currentSource();
      if (src == null) return null;
      final next = routes.resolve(target, src);
      if (next == null) {
        stderr.writeln(
          '[route] no next-hop for ${target.user ?? "?"}@${target.host} '
          'from ${src.address.address}',
        );
      }
      return next;
    },
  );

  const parser = SipParser();

  final sub = transport.incoming.listen((inbound) {
    final src = inbound.source;
    final isFromPbx = routes.isFromPbx(src);
    final isFromProvider = routes.providerFromSource(src) != null;
    if (!isFromPbx && !isFromProvider) {
      stderr.writeln('[acl] refusing traffic from $src');
      return;
    }

    unawaited(
      _processInbound(
        inbound: inbound,
        toPbx: isFromProvider, // provider -> PBX means scrub-to-pbx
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
  required bool toPbx,
  required SipParser parser,
  required _AnchorSupervisor anchor,
  required StatefulProxy proxy,
  required SipTransport transport,
}) async {
  final message = inbound.message;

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
      // Malformed CSeq — let StatefulProxy handle/drop.
    }
    _dispatch(inbound, inbound, proxy);
    return;
  }

  final request = message as SipRequest;
  final scrubbed = _scrubRequest(request, toPbx: toPbx, parser: parser);
  var effectiveRequest = scrubbed ?? request;

  final method = effectiveRequest.method.toUpperCase();
  final callId = effectiveRequest.callId;

  if (callId != null && (method == 'BYE' || method == 'CANCEL')) {
    anchor.scheduleRelease(callId, reason: method);
  }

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
// Anchor supervisor  (identical to pbx_provider_anchor_trunk.dart)
// ---------------------------------------------------------------------------

final class _AnchorSupervisor {
  _AnchorSupervisor({required this.media});

  final _MediaProxyClient media;
  final SipParser _parser = const SipParser();
  final Map<String, _CallState> _calls = <String, _CallState>{};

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
      _calls.remove(callId);
      return null;
    }
  }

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
// Request scrubber
// ---------------------------------------------------------------------------

SipRequest? _scrubRequest(
  SipRequest req, {
  required bool toPbx,
  required SipParser parser,
}) {
  final builder = SipWireBuilder.from(req);
  var changed = false;

  while (builder.removeFirstHeader('route')) {
    changed = true;
  }

  final blocklist = toPbx ? _stripToPbx : _stripToProvider;
  for (final name in blocklist) {
    while (builder.removeFirstHeader(name)) {
      changed = true;
    }
  }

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
    final body = jsonEncode({
      'callId': callId,
      'fromTag': fromTag,
      'sdp': sdp,
    });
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
// Config loading
// ---------------------------------------------------------------------------

class _CliError implements Exception {
  _CliError(this.message);
  final String message;
}

/// Parse argv, load `--config` if given, apply CLI overrides on top of
/// the file (or on top of the built-in demo defaults).
Future<_Config> _loadConfig(List<String> argv) async {
  String? configPath;
  String? bindArg;
  String? advertiseArg;
  String? pbxArg;
  String? mediaProxyArg;
  String? authTokenArg;

  for (var i = 0; i < argv.length; i++) {
    final a = argv[i];
    String take() {
      if (i + 1 >= argv.length) throw _CliError('missing value for $a');
      return argv[++i];
    }

    switch (a) {
      case '--config':
        configPath = take();
      case '--bind':
        bindArg = take();
      case '--advertise':
        advertiseArg = take();
      case '--pbx':
        pbxArg = take();
      case '--media-proxy':
        mediaProxyArg = take();
      case '--auth-token':
        authTokenArg = take();
      case '-h' || '--help':
        stdout.writeln(_help);
        exit(0);
      default:
        throw _CliError('unknown arg: $a');
    }
  }

  final base = configPath != null
      ? await _readJsonConfig(configPath)
      : _demoDefaults();

  final bind = _parseEndpoint(bindArg ?? base.bindRaw, defaultPort: 5060);
  final advertise = _parseEndpoint(
    advertiseArg ?? base.advertiseRaw ?? base.bindRaw,
    defaultPort: 5060,
  );
  final pbx = _parseEndpoint(pbxArg ?? base.pbxRaw, defaultPort: 5060);
  final mediaProxyUrl = Uri.parse(mediaProxyArg ?? base.mediaProxyUrlRaw);
  final authToken = authTokenArg ?? base.mediaAuthToken;

  if (base.providers.isEmpty) {
    throw _CliError('at least one provider must be configured');
  }
  // Guard against a lone catch-all with no real routing intent.
  if (base.providers.every((p) => p.prefixes.length == 1 &&
      p.prefixes.single == '*')) {
    stderr.writeln('[warn] no explicit prefixes configured — every outbound '
        'call will hit the catch-all provider');
  }

  return _Config(
    bind: bind,
    advertise: advertise,
    pbx: pbx,
    providers: base.providers,
    mediaProxyUrl: mediaProxyUrl,
    mediaAuthToken: authToken,
  );
}

/// Intermediate shape between JSON / defaults and the resolved [_Config].
class _Draft {
  _Draft({
    required this.bindRaw,
    required this.advertiseRaw,
    required this.pbxRaw,
    required this.providers,
    required this.mediaProxyUrlRaw,
    required this.mediaAuthToken,
  });

  final String bindRaw;
  final String? advertiseRaw;
  final String pbxRaw;
  final List<_Provider> providers;
  final String mediaProxyUrlRaw;
  final String? mediaAuthToken;
}

Future<_Draft> _readJsonConfig(String path) async {
  final file = File(path);
  if (!await file.exists()) {
    throw _CliError('config file not found: $path');
  }
  final Object? root;
  try {
    root = jsonDecode(await file.readAsString());
  } on FormatException catch (e) {
    throw _CliError('invalid JSON in $path: ${e.message}');
  }
  if (root is! Map) {
    throw _CliError('config root must be a JSON object');
  }

  final bindRaw = (root['bind'] as String?) ?? '0.0.0.0:5060';
  final advertiseRaw = root['advertise'] as String?;
  final pbxRaw = root['pbx'] as String?;
  if (pbxRaw == null) throw _CliError('config: "pbx" is required');

  final providersJson = root['providers'];
  if (providersJson is! List || providersJson.isEmpty) {
    throw _CliError('config: "providers" must be a non-empty array');
  }
  final providers = <_Provider>[];
  for (final entry in providersJson) {
    if (entry is! Map) {
      throw _CliError('config: each provider must be an object');
    }
    final name = entry['name'] as String?;
    final endpoint = entry['endpoint'] as String?;
    final prefixesRaw = entry['prefixes'];
    if (name == null || endpoint == null || prefixesRaw is! List) {
      throw _CliError(
        'config: provider entry needs name, endpoint, prefixes[]',
      );
    }
    final prefixes = <String>[
      for (final p in prefixesRaw)
        if (p is String && p.isNotEmpty) p,
    ];
    if (prefixes.isEmpty) {
      throw _CliError('config: provider "$name" has no non-empty prefixes');
    }
    providers.add(
      _Provider(
        name: name,
        endpoint: _parseEndpoint(endpoint, defaultPort: 5060),
        prefixes: prefixes,
      ),
    );
  }

  final mp = root['mediaProxy'];
  final mediaProxyUrlRaw = mp is Map
      ? (mp['url'] as String? ?? 'http://127.0.0.1:8086')
      : 'http://127.0.0.1:8086';
  final mediaAuthToken = mp is Map ? mp['authToken'] as String? : null;

  return _Draft(
    bindRaw: bindRaw,
    advertiseRaw: advertiseRaw,
    pbxRaw: pbxRaw,
    providers: providers,
    mediaProxyUrlRaw: mediaProxyUrlRaw,
    mediaAuthToken: mediaAuthToken,
  );
}

/// Built-in demo fleet — 6 providers with sample E.164 prefixes.
/// Overridable at any time by supplying `--config`.
_Draft _demoDefaults() {
  return _Draft(
    bindRaw: '0.0.0.0:5060',
    advertiseRaw: null,
    pbxRaw: '10.1.8.222:5060',
    mediaProxyUrlRaw: 'http://127.0.0.1:8086',
    mediaAuthToken: null,
    providers: [
      _Provider(
        name: 'zambia-a',
        endpoint: _parseEndpoint('10.13.96.10:5060', defaultPort: 5060),
        prefixes: const ['+260'],
      ),
      _Provider(
        name: 'zambia-b',
        endpoint: _parseEndpoint('10.13.96.11:5060', defaultPort: 5060),
        prefixes: const ['+260'],
      ),
      _Provider(
        name: 'south-africa',
        endpoint: _parseEndpoint('10.13.96.20:5060', defaultPort: 5060),
        prefixes: const ['+27'],
      ),
      _Provider(
        name: 'namibia',
        endpoint: _parseEndpoint('10.13.96.30:5060', defaultPort: 5060),
        prefixes: const ['+264'],
      ),
      _Provider(
        name: 'botswana',
        endpoint: _parseEndpoint('10.13.96.40:5060', defaultPort: 5060),
        prefixes: const ['+267'],
      ),
      _Provider(
        name: 'default',
        endpoint: _parseEndpoint('10.13.96.50:5060', defaultPort: 5060),
        prefixes: const ['*'],
      ),
    ],
  );
}

Endpoint _parseEndpoint(String s, {required int defaultPort}) {
  final i = s.lastIndexOf(':');
  final host = i < 0 ? s : s.substring(0, i);
  final port = i < 0
      ? defaultPort
      : (int.tryParse(s.substring(i + 1)) ??
          (throw _CliError('bad port in "$s"')));
  return Endpoint(
    address: InternetAddress(host),
    port: port,
    protocol: TransportProtocol.udp,
  );
}

const _help = '''
Usage:
  dart run packages/sip_proxy/example/pbx_multi_provider_anchor_trunk.dart [options]

Options:
  --config FILE          JSON configuration file (see schema below).
                         If omitted, a built-in demo fleet of 6 providers
                         is used.
  --bind HOST:PORT       Override config `bind` (default 0.0.0.0:5060).
  --advertise HOST:PORT  Override config `advertise` (default = --bind).
  --pbx HOST:PORT        Override config `pbx`.
  --media-proxy URL      Override config `mediaProxy.url`.
  --auth-token TOKEN     Override config `mediaProxy.authToken`.
  -h, --help             Show this message.

Config JSON schema (all string ports default to 5060 if omitted):

  {
    "bind":      "0.0.0.0:5060",
    "advertise": "10.13.96.1:5060",
    "pbx":       "10.1.8.222:5060",
    "providers": [
      { "name": "zambia-a",     "endpoint": "10.13.96.10:5060", "prefixes": ["+260"] },
      { "name": "zambia-b",     "endpoint": "10.13.96.11:5060", "prefixes": ["+260"] },
      { "name": "south-africa", "endpoint": "10.13.96.20:5060", "prefixes": ["+27"]  },
      { "name": "namibia",      "endpoint": "10.13.96.30:5060", "prefixes": ["+264"] },
      { "name": "botswana",     "endpoint": "10.13.96.40:5060", "prefixes": ["+267"] },
      { "name": "default",      "endpoint": "10.13.96.50:5060", "prefixes": ["*"]    }
    ],
    "mediaProxy": {
      "url":       "http://127.0.0.1:8086",
      "authToken": "secret"
    }
  }

Routing:
  * Request from PBX  -> longest-prefix match against every provider's
    "prefixes" list, applied to the E.164-normalised Request-URI user.
    A prefix of "*" is a catch-all fallback (only used when nothing else
    matched). Leading "00" is normalised to "+" before matching.
  * Request from any known provider IP -> forwarded to the PBX.
  * Request from any other IP -> refused at the ACL.

Header / SDP scrubbing (identical to the single-provider trunk):
  * Route: all occurrences stripped, both directions.
  * On requests to the PBX only: P-* / Session-Expires / Min-SE /
    History-Info / Reason / Privacy / Diversion dropped; Supported /
    Require have "100rel, timer, histinfo, precondition" filtered out.
  * SDP attributes a=curr / a=des / a=conf (RFC 3312) and a=3gOoBTC
    (Huawei/3GPP vendor) dropped in both directions.

Anchoring:
  * Initial INVITE bodies are rewritten via POST /anchor/offer before
    forwarding.
  * 2xx-to-INVITE bodies are rewritten via POST /anchor/answer on the
    outbound send path so response retransmits reuse the cached rewrite.
  * BYE / CANCEL / final failure to INVITE triggers DELETE /calls/{id}.
''';
