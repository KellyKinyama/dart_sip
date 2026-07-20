// anchoring_demo: end-to-end, zero-setup demo of the AnchoringRouter
// from `anchoring_proxy_server.dart`.
//
// Nothing is mocked. Every server in this diagram is the same code that
// would run in production — the media proxy is a real
// `MediaProxyServer` (the exact class `bin/media_proxy.dart` boots),
// the SIP proxy is a real `SipProxyRunner` driving the real
// `AnchoringRouter`, and RTP actually flows through the anchor:
//
//   +--------+  INVITE   +--------------+  INVITE'  +--------+
//   |  UAC   | --------> | Anchoring    | --------> |  UAS   |
//   |(alice) | <-------- |    proxy     | <-------- | (bob)  |
//   +--------+  200 OK'  +--------------+  200 OK   +--------+
//        |                     ^   |                    |
//        |                     |   v                    |
//        |            +--------------------+            |
//        +---RTP----->| MediaProxyServer   |<---RTP-----+
//        <---RTP------|  (real deployable) |------RTP--->
//                     +--------------------+
//
// The demo drives an INVITE / 200 OK / ACK / BYE cycle and asserts:
//
//   1. The INVITE the UAS receives has SDP c=/m= naming the anchor
//      address and port, not the UAC's real media IP (10.8.8.8).
//   2. The 200 OK the UAC receives has SDP c=/m= naming the anchor
//      address and port, not the UAS's real media IP (10.9.9.9).
//   3. Real RTP frames from alice reach bob through the anchor and
//      vice versa (bidirectional forwarding), for both mandatory G.711
//      variants (PT 0 / PCMU / µ-law and PT 8 / PCMA / A-law).
//   4. After BYE, the media proxy's GET /calls no longer lists the
//      Call-ID (release fired).
//
// Loopback deployment can't demonstrate a different public IP for the
// anchor — every socket here binds to 127.0.0.1. The leak check (SDP
// must not contain 10.8.8.8 / 10.9.9.9) still catches any regression
// that would forward the origin address unchanged.
//
// Prerequisites:
//   - The sibling `rtpengine_dart` package resolves via the path dep in
//     `pubspec.yaml` (dev_dependencies). No external processes.
//
// Run from the package root:
//   dart run example/anchoring_demo.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:rtpengine_dart/rtpengine_dart.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_transport/sip_transport.dart';

import 'anchoring_proxy_server.dart' show AnchoringRouter;

// Caller's "real" media IP that must NEVER appear in the SDP bob receives.
const _aliceMediaIp = '10.8.8.8';
const _aliceMediaPort = 30002;

// Callee's "real" media IP that must NEVER appear in the SDP alice receives.
const _bobMediaIp = '10.9.9.9';
const _bobMediaPort = 30000;

const _callId = 'anchor-demo-call-1';

Future<void> main() async {
  // ---- 1. Real media proxy ---------------------------------------------
  // Exactly the object graph `bin/media_proxy.dart` builds — a MediaProxy
  // behind a shelf-based control server on an ephemeral port.
  final mediaProxy = MediaProxy(
    advertiseAddress: InternetAddress.loopbackIPv4,
    portMin: 44000,
    portMax: 44200,
  );
  final mediaServer = MediaProxyServer(
    config: MediaProxyServerConfig(
      controlAddress: InternetAddress.loopbackIPv4,
      controlPort: 0,
    ),
    proxy: mediaProxy,
  );
  await mediaServer.start();
  print('[media] control on ${mediaServer.url}');
  print(
    '[media] advertise ${mediaProxy.advertiseAddress.address}, '
    'ports ${mediaProxy.portMin}-${mediaProxy.portMax}',
  );

  // ---- 2. UAS (real UDP endpoint that speaks minimal SIP) --------------
  final uas = await _Uas.start();
  print('[uas ] on ${uas.socket.address.address}:${uas.socket.port}');

  // ---- 3. Real anchoring SIP proxy -------------------------------------
  final sipProxy = await _startAnchoringProxy(mediaBase: mediaServer.url);
  print('[sip ] on ${sipProxy.transport.localEndpoint}');

  // ---- 4. UAC + media sockets ------------------------------------------
  final uac = await _Uac.start(
    proxyEndpoint:
        '${sipProxy.transport.localEndpoint.address.address}:${sipProxy.transport.localEndpoint.port}',
    uasEndpoint: '${uas.socket.address.address}:${uas.socket.port}',
  );
  print('[uac ] on ${uac.socket.address.address}:${uac.socket.port}');

  final aliceRtp = await RawDatagramSocket.bind(
    InternetAddress.loopbackIPv4,
    0,
  );
  final bobRtp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);

  final api = _MediaHttp(base: mediaServer.url);

  try {
    // -------- INVITE --------
    print('\n--- INVITE ---');
    await uac.sendInvite();
    await uas.awaitInvite().timeout(const Duration(seconds: 3));
    final uasSdp = uas.receivedInvite!.body;
    print('[uas ] received SDP:\n${_indent(uasSdp)}');
    _assertRewritten(
      uasSdp,
      expectedHost: mediaProxy.advertiseAddress.address,
      forbiddenHost: _aliceMediaIp,
      label: 'invite->uas',
    );
    final bobProxyEp = _parseSdpEndpoint(uasSdp);
    print(
      '[assert] UAS SDP names anchor '
      '${bobProxyEp.host}:${bobProxyEp.port} '
      '(no leak of $_aliceMediaIp) ✓',
    );

    // -------- 200 OK --------
    print('\n--- 200 OK ---');
    await uas.sendOk();
    await uac.awaitOk().timeout(const Duration(seconds: 3));
    final uacSdp = uac.receivedOk!.body;
    print('[uac ] received SDP:\n${_indent(uacSdp)}');
    _assertRewritten(
      uacSdp,
      expectedHost: mediaProxy.advertiseAddress.address,
      forbiddenHost: _bobMediaIp,
      label: '200->uac',
    );
    final aliceProxyEp = _parseSdpEndpoint(uacSdp);
    print(
      '[assert] UAC SDP names anchor '
      '${aliceProxyEp.host}:${aliceProxyEp.port} '
      '(no leak of $_bobMediaIp) ✓',
    );

    // -------- ACK --------
    print('\n--- ACK ---');
    await uac.sendAck();
    await uas.awaitAck().timeout(const Duration(seconds: 3));
    print('[assert] UAS received ACK ✓');

    // -------- Real RTP through the anchor -----------------------------
    print('\n--- RTP forwarding (G.711 µ-law + A-law) ---');
    final bobInbox = <int>[];
    final aliceInbox = <int>[];
    final bobSub = bobRtp.listen((event) {
      if (event != RawSocketEvent.read) return;
      final dg = bobRtp.receive();
      if (dg != null) bobInbox.add(dg.data.length);
    });
    final aliceSub = aliceRtp.listen((event) {
      if (event != RawSocketEvent.read) return;
      final dg = aliceRtp.receive();
      if (dg != null) aliceInbox.add(dg.data.length);
    });

    // Symmetric-RTP bootstrap: each side must send at least one packet
    // so the anchor learns the peer's ephemeral source port.
    aliceRtp.send(
      _rtp(seq: 0, ts: 0, ssrc: 0xA11CE0, pt: 0, payloadByte: 0xFF),
      InternetAddress(aliceProxyEp.host),
      aliceProxyEp.port,
    );
    bobRtp.send(
      _rtp(seq: 0, ts: 0, ssrc: 0xB0BB0B, pt: 0, payloadByte: 0xFF),
      InternetAddress(bobProxyEp.host),
      bobProxyEp.port,
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // 10 PCMU frames each way (payload type 0 = mandatory µ-law).
    for (var i = 0; i < 10; i++) {
      aliceRtp.send(
        _rtp(
          seq: 100 + i,
          ts: 8000 + i * 160,
          ssrc: 0xA11CE0,
          pt: 0,
          payloadByte: 0xFF,
        ),
        InternetAddress(aliceProxyEp.host),
        aliceProxyEp.port,
      );
      bobRtp.send(
        _rtp(
          seq: 200 + i,
          ts: 16000 + i * 160,
          ssrc: 0xB0BB0B,
          pt: 0,
          payloadByte: 0xFF,
        ),
        InternetAddress(bobProxyEp.host),
        bobProxyEp.port,
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    // 5 PCMA frames each way (payload type 8 = mandatory A-law).
    // The anchor is codec-agnostic; this exercises the second mandatory
    // G.711 variant end-to-end.
    for (var i = 0; i < 5; i++) {
      aliceRtp.send(
        _rtp(
          seq: 300 + i,
          ts: 24000 + i * 160,
          ssrc: 0xA11CE0,
          pt: 8,
          payloadByte: 0xD5,
        ),
        InternetAddress(aliceProxyEp.host),
        aliceProxyEp.port,
      );
      bobRtp.send(
        _rtp(
          seq: 400 + i,
          ts: 32000 + i * 160,
          ssrc: 0xB0BB0B,
          pt: 8,
          payloadByte: 0xD5,
        ),
        InternetAddress(bobProxyEp.host),
        bobProxyEp.port,
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));

    await aliceSub.cancel();
    await bobSub.cancel();

    print(
      '[rtp ] alice -> anchor -> bob : bob received '
      '${bobInbox.length} datagrams (expected ≥ 15)',
    );
    print(
      '[rtp ] bob   -> anchor -> alice: alice received '
      '${aliceInbox.length} datagrams (expected ≥ 15)',
    );
    if (bobInbox.length < 15 || aliceInbox.length < 15) {
      throw StateError(
        'RTP forwarding degraded: '
        'bob=${bobInbox.length}, alice=${aliceInbox.length}',
      );
    }
    print('[assert] bidirectional RTP through anchor ✓');

    // Peek at the media proxy's per-leg stats to prove packets actually
    // traversed the anchor process (not just the sockets).
    final legStats = await api.get('/calls/$_callId/stats');
    print('[media] GET /calls/$_callId/stats:');
    final legs = legStats['legs'] as Map<String, Object?>;
    for (final e in legs.entries) {
      final s = e.value as Map<String, Object?>;
      print(
        '  ${e.key}: in=${s['packetsIn']} out=${s['packetsOut']} '
        'peer=${s['peerAddress']}:${s['peerRtpPort']}',
      );
    }

    // -------- BYE --------
    print('\n--- BYE ---');
    final callsBeforeBye =
        (await api.get('/calls'))['callIds'] as List<Object?>;
    if (!callsBeforeBye.contains(_callId)) {
      throw StateError(
        'media proxy /calls missing $_callId before BYE: '
        '$callsBeforeBye',
      );
    }
    print('[media] GET /calls before BYE -> $callsBeforeBye');

    await uac.sendBye();
    await uas.awaitBye().timeout(const Duration(seconds: 3));
    print('[assert] UAS received BYE ✓');

    // Give the anchoring router a tick to fire its release call.
    await Future<void>.delayed(const Duration(milliseconds: 200));

    final callsAfterBye = (await api.get('/calls'))['callIds'] as List<Object?>;
    print('[media] GET /calls after BYE  -> $callsAfterBye');
    if (callsAfterBye.contains(_callId)) {
      throw StateError('call still anchored after BYE: $callsAfterBye');
    }
    print('[assert] media proxy released $_callId after BYE ✓');

    print('\nOK: anchoring demo complete.');
  } catch (e, st) {
    stderr.writeln('FAIL: $e\n$st');
    exitCode = 1;
  } finally {
    aliceRtp.close();
    bobRtp.close();
    api.close();
    await uac.close();
    await uas.close();
    await sipProxy.stop();
    await mediaServer.stop();
  }
}

// ---------------------------------------------------------------------------
// Anchoring proxy bootstrap (wraps StatelessProxy + AnchoringRouter).
// ---------------------------------------------------------------------------

class _RunningProxy {
  _RunningProxy(this.transport, this.runner, this.router);
  final UdpSipTransport transport;
  final SipProxyRunner runner;
  final AnchoringRouter router;

  Future<void> stop() async {
    await runner.stop();
    router.close();
    await transport.close();
  }
}

Future<_RunningProxy> _startAnchoringProxy({required Uri mediaBase}) async {
  final transport = UdpSipTransport(
    bindAddress: InternetAddress.loopbackIPv4,
    bindPort: 0,
  );
  await transport.start();
  final inner = StatelessProxy(localEndpoint: transport.localEndpoint);
  final router = AnchoringRouter(inner: inner, mediaProxyBase: mediaBase);
  final runner = SipProxyRunner(
    transport: transport,
    router: router,
    onDrop: (drop, msg) =>
        stderr.writeln('[sip:drop] ${drop.reason} (from ${msg.source})'),
    onRouterError: (e, st) => stderr.writeln('[sip:error] $e'),
  );
  await runner.start();
  return _RunningProxy(transport, runner, router);
}

// ---------------------------------------------------------------------------
// Tiny HTTP client used for the demo's own assertions against the media
// proxy's /calls and /calls/{id}/stats endpoints. The AnchoringRouter
// uses its own HttpClient internally.
// ---------------------------------------------------------------------------

class _MediaHttp {
  _MediaHttp({required this.base});
  final Uri base;
  final HttpClient _http = HttpClient();

  Future<Map<String, Object?>> get(String path) async {
    final req = await _http.getUrl(base.resolve(path));
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    if (res.statusCode >= 300) {
      throw StateError('GET $path -> ${res.statusCode}: $text');
    }
    return jsonDecode(text) as Map<String, Object?>;
  }

  void close() => _http.close(force: true);
}

// ---------------------------------------------------------------------------
// Synthetic UAC (RFC 3261 §17 UAC minus retransmit / timers).
// ---------------------------------------------------------------------------

class _Uac {
  _Uac._(this.socket, this.proxyAddr, this.proxyPort, this.uasEndpoint);

  final RawDatagramSocket socket;
  final InternetAddress proxyAddr;
  final int proxyPort;
  final String uasEndpoint;

  final Completer<_ParsedMessage> _okCompleter = Completer<_ParsedMessage>();
  _ParsedMessage? receivedOk;
  String? _bobTag;

  static Future<_Uac> start({
    required String proxyEndpoint,
    required String uasEndpoint,
  }) async {
    final s = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final parts = proxyEndpoint.split(':');
    final self = _Uac._(
      s,
      InternetAddress(parts[0]),
      int.parse(parts[1]),
      uasEndpoint,
    );
    s.listen((event) {
      if (event != RawSocketEvent.read) return;
      final dg = s.receive();
      if (dg == null) return;
      final msg = _ParsedMessage.parse(dg.data);
      if (msg.startLine.startsWith('SIP/2.0 200') &&
          !self._okCompleter.isCompleted) {
        self.receivedOk = msg;
        final to = msg.header('to') ?? '';
        final tagMatch = RegExp(r';tag=([^;>\s]+)').firstMatch(to);
        self._bobTag = tagMatch?.group(1);
        self._okCompleter.complete(msg);
      }
    });
    return self;
  }

  Future<void> sendInvite() async {
    const body =
        'v=0\r\n'
        'o=- 1 1 IN IP4 $_aliceMediaIp\r\n'
        's=demo\r\n'
        'c=IN IP4 $_aliceMediaIp\r\n'
        't=0 0\r\n'
        'm=audio $_aliceMediaPort RTP/AVP 0 8\r\n'
        'a=rtpmap:0 PCMU/8000\r\n'
        'a=rtpmap:8 PCMA/8000\r\n';
    final headers = StringBuffer()
      ..write('INVITE sip:bob@$uasEndpoint SIP/2.0\r\n')
      ..write(
        'Via: SIP/2.0/UDP ${socket.address.address}:${socket.port}'
        ';branch=z9hG4bK-uac-invite;rport\r\n',
      )
      ..write('From: <sip:alice@example.invalid>;tag=alice\r\n')
      ..write('To: <sip:bob@$uasEndpoint>\r\n')
      ..write('Call-ID: $_callId\r\n')
      ..write('CSeq: 1 INVITE\r\n')
      ..write('Max-Forwards: 70\r\n')
      ..write(
        'Contact: <sip:alice@${socket.address.address}:${socket.port}>\r\n',
      )
      ..write('Content-Type: application/sdp\r\n')
      ..write('Content-Length: ${utf8.encode(body).length}\r\n\r\n')
      ..write(body);
    socket.send(utf8.encode(headers.toString()), proxyAddr, proxyPort);
  }

  Future<_ParsedMessage> awaitOk() => _okCompleter.future;

  Future<void> sendAck() async {
    final ack = StringBuffer()
      ..write('ACK sip:bob@$uasEndpoint SIP/2.0\r\n')
      ..write(
        'Via: SIP/2.0/UDP ${socket.address.address}:${socket.port}'
        ';branch=z9hG4bK-uac-ack;rport\r\n',
      )
      ..write('From: <sip:alice@example.invalid>;tag=alice\r\n')
      ..write('To: <sip:bob@$uasEndpoint>')
      ..write(_bobTag != null ? ';tag=$_bobTag\r\n' : '\r\n')
      ..write('Call-ID: $_callId\r\n')
      ..write('CSeq: 1 ACK\r\n')
      ..write('Max-Forwards: 70\r\n')
      ..write('Content-Length: 0\r\n\r\n');
    socket.send(utf8.encode(ack.toString()), proxyAddr, proxyPort);
  }

  Future<void> sendBye() async {
    final bye = StringBuffer()
      ..write('BYE sip:bob@$uasEndpoint SIP/2.0\r\n')
      ..write(
        'Via: SIP/2.0/UDP ${socket.address.address}:${socket.port}'
        ';branch=z9hG4bK-uac-bye;rport\r\n',
      )
      ..write('From: <sip:alice@example.invalid>;tag=alice\r\n')
      ..write('To: <sip:bob@$uasEndpoint>')
      ..write(_bobTag != null ? ';tag=$_bobTag\r\n' : '\r\n')
      ..write('Call-ID: $_callId\r\n')
      ..write('CSeq: 2 BYE\r\n')
      ..write('Max-Forwards: 70\r\n')
      ..write('Content-Length: 0\r\n\r\n');
    socket.send(utf8.encode(bye.toString()), proxyAddr, proxyPort);
  }

  Future<void> close() async {
    socket.close();
  }
}

// ---------------------------------------------------------------------------
// Synthetic UAS (RFC 3261 §17 UAS minus retransmit / timers).
// ---------------------------------------------------------------------------

class _Uas {
  _Uas._(this.socket);
  final RawDatagramSocket socket;

  final Completer<_ParsedMessage> _inviteCompleter =
      Completer<_ParsedMessage>();
  final Completer<_ParsedMessage> _ackCompleter = Completer<_ParsedMessage>();
  final Completer<_ParsedMessage> _byeCompleter = Completer<_ParsedMessage>();

  _ParsedMessage? receivedInvite;
  Endpoint? _sender;

  static Future<_Uas> start() async {
    final s = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final self = _Uas._(s);
    s.listen((event) {
      if (event != RawSocketEvent.read) return;
      final dg = s.receive();
      if (dg == null) return;
      self._sender = Endpoint(
        address: dg.address,
        port: dg.port,
        protocol: TransportProtocol.udp,
      );
      final msg = _ParsedMessage.parse(dg.data);
      if (msg.startLine.startsWith('INVITE ') &&
          !self._inviteCompleter.isCompleted) {
        self.receivedInvite = msg;
        self._inviteCompleter.complete(msg);
      } else if (msg.startLine.startsWith('ACK ') &&
          !self._ackCompleter.isCompleted) {
        self._ackCompleter.complete(msg);
      } else if (msg.startLine.startsWith('BYE ') &&
          !self._byeCompleter.isCompleted) {
        self._byeCompleter.complete(msg);
        self._reply200ToBye(msg);
      }
    });
    return self;
  }

  Future<_ParsedMessage> awaitInvite() => _inviteCompleter.future;
  Future<_ParsedMessage> awaitAck() => _ackCompleter.future;
  Future<_ParsedMessage> awaitBye() => _byeCompleter.future;

  Future<void> sendOk() async {
    final invite = receivedInvite!;
    const body =
        'v=0\r\n'
        'o=- 2 2 IN IP4 $_bobMediaIp\r\n'
        's=demo\r\n'
        'c=IN IP4 $_bobMediaIp\r\n'
        't=0 0\r\n'
        'm=audio $_bobMediaPort RTP/AVP 0 8\r\n'
        'a=rtpmap:0 PCMU/8000\r\n'
        'a=rtpmap:8 PCMA/8000\r\n';
    final ok = StringBuffer()..write('SIP/2.0 200 OK\r\n');
    for (final v in invite.headersOf('via')) {
      ok.write('Via: $v\r\n');
    }
    final to = invite.header('to') ?? '';
    final toWithTag = to.contains(';tag=') ? to : '$to;tag=bob';
    ok
      ..write('From: ${invite.header('from')}\r\n')
      ..write('To: $toWithTag\r\n')
      ..write('Call-ID: ${invite.header('call-id')}\r\n')
      ..write('CSeq: ${invite.header('cseq')}\r\n')
      ..write('Contact: <sip:bob@${socket.address.address}:${socket.port}>\r\n')
      ..write('Content-Type: application/sdp\r\n')
      ..write('Content-Length: ${utf8.encode(body).length}\r\n\r\n')
      ..write(body);
    socket.send(utf8.encode(ok.toString()), _sender!.address, _sender!.port);
  }

  void _reply200ToBye(_ParsedMessage bye) {
    final resp = StringBuffer()..write('SIP/2.0 200 OK\r\n');
    for (final v in bye.headersOf('via')) {
      resp.write('Via: $v\r\n');
    }
    resp
      ..write('From: ${bye.header('from')}\r\n')
      ..write('To: ${bye.header('to')}\r\n')
      ..write('Call-ID: ${bye.header('call-id')}\r\n')
      ..write('CSeq: ${bye.header('cseq')}\r\n')
      ..write('Content-Length: 0\r\n\r\n');
    socket.send(utf8.encode(resp.toString()), _sender!.address, _sender!.port);
  }

  Future<void> close() async {
    socket.close();
  }
}

// ---------------------------------------------------------------------------
// Minimal SIP wire message parser — enough to pull headers + body out
// of a raw datagram for the demo's assertions.
// ---------------------------------------------------------------------------

class _ParsedMessage {
  _ParsedMessage(this.startLine, this.headers, this.body);
  final String startLine;
  final List<MapEntry<String, String>> headers;
  final String body;

  static _ParsedMessage parse(List<int> bytes) {
    final text = utf8.decode(bytes);
    final sep = text.indexOf('\r\n\r\n');
    final headBlock = sep >= 0 ? text.substring(0, sep) : text;
    final body = sep >= 0 ? text.substring(sep + 4) : '';
    final lines = headBlock.split('\r\n');
    final start = lines.first;
    final headers = <MapEntry<String, String>>[];
    for (var i = 1; i < lines.length; i++) {
      final line = lines[i];
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final name = line.substring(0, colon).trim().toLowerCase();
      final value = line.substring(colon + 1).trim();
      headers.add(MapEntry(name, value));
    }
    return _ParsedMessage(start, headers, body);
  }

  String? header(String name) {
    final n = name.toLowerCase();
    for (final h in headers) {
      if (h.key == n) return h.value;
    }
    return null;
  }

  Iterable<String> headersOf(String name) {
    final n = name.toLowerCase();
    return headers.where((h) => h.key == n).map((h) => h.value);
  }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

void _assertRewritten(
  String sdp, {
  required String expectedHost,
  required String forbiddenHost,
  required String label,
}) {
  if (!sdp.contains('c=IN IP4 $expectedHost')) {
    throw StateError(
      '[$label] anchor host $expectedHost missing from c= line\n$sdp',
    );
  }
  if (sdp.contains(forbiddenHost)) {
    throw StateError('[$label] SDP leaks origin host $forbiddenHost\n$sdp');
  }
}

/// Extract the `c=IN IP4 <host>` and the first `m=audio <port>` from an
/// SDP body. Sufficient for this demo's assertions and RTP targeting.
({String host, int port}) _parseSdpEndpoint(String sdp) {
  String? host;
  int? port;
  for (final raw in const LineSplitter().convert(sdp)) {
    final line = raw.trimRight();
    if (line.startsWith('c=IN IP4 ')) {
      host = line.substring('c=IN IP4 '.length).trim();
    } else if (line.startsWith('m=audio ')) {
      final parts = line.split(' ');
      if (parts.length >= 2) port = int.tryParse(parts[1]);
    }
    if (host != null && port != null) break;
  }
  if (host == null || port == null) {
    throw StateError('could not parse SDP:\n$sdp');
  }
  return (host: host, port: port);
}

String _indent(String s) =>
    s.trim().split('\n').map((l) => '      ${l.trimRight()}').join('\n');

/// Build one RTP/AVP packet with 160 bytes of constant [payloadByte]
/// (0xFF for µ-law silence, 0xD5 for A-law silence).
Uint8List _rtp({
  required int seq,
  required int ts,
  required int ssrc,
  required int pt,
  required int payloadByte,
}) {
  final pkt = Uint8List(12 + 160);
  final bd = ByteData.sublistView(pkt);
  pkt[0] = 0x80; // V=2
  pkt[1] = pt & 0x7F;
  bd.setUint16(2, seq, Endian.big);
  bd.setUint32(4, ts, Endian.big);
  bd.setUint32(8, ssrc, Endian.big);
  for (var i = 12; i < pkt.length; i++) {
    pkt[i] = payloadByte;
  }
  return pkt;
}
