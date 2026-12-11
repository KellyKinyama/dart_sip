@Tags(['interop'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sip_media/sip_media.dart';
import 'package:test/test.dart';

/// rtpengine_dart lives in the sibling dart-webrtc repository.
final _packageDir = Directory('../../../dart-webrtc/rtpengine_dart').absolute;
final _binaryPath = '${_packageDir.path}/bin/rtpengine_dart.dart';

/// Reserve a free TCP port by binding ephemerally, then releasing.
/// There's a TOCTOU race against the server bind, but for a local
/// interop test on a quiet machine that's fine.
Future<int> _freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  await s.close();
  return port;
}

/// Spawn the rtpengine_dart REST server on a random loopback port,
/// wait until /ping responds, return the (process, baseUri) pair.
Future<(Process, Uri)> _spawnEngine() async {
  final port = await _freePort();
  final proc = await Process.start('dart', [
    'run',
    'bin/rtpengine_dart.dart',
    '--listen=127.0.0.1:$port',
    '--log-level=WARNING',
  ], workingDirectory: _packageDir.path);
  // Drain stdout/stderr so the process doesn't block on a full pipe.
  unawaited(proc.stdout.transform(utf8.decoder).drain<void>());
  unawaited(proc.stderr.transform(utf8.decoder).drain<void>());

  final base = Uri.parse('http://127.0.0.1:$port');
  final client = RtpengineClient.http(baseUri: base);
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (DateTime.now().isBefore(deadline)) {
    try {
      final resp = await client.ping();
      if (resp.contains('pong')) {
        await client.close();
        return (proc, base);
      }
    } on Object {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
  await client.close();
  proc.kill();
  throw StateError('rtpengine_dart did not become ready on $base');
}

void main() {
  final binaryPresent = File(_binaryPath).existsSync();

  group(
    'rtpengine_dart real binary',
    skip: binaryPresent
        ? null
        : 'rtpengine_dart binary not present at $_binaryPath',
    () {
      late Process proc;
      late Uri baseUri;
      late RtpengineClient client;

      setUpAll(() async {
        final r = await _spawnEngine();
        proc = r.$1;
        baseUri = r.$2;
        client = RtpengineClient.http(baseUri: baseUri);
      });

      tearDownAll(() async {
        await client.close();
        proc.kill();
        await proc.exitCode.timeout(
          const Duration(seconds: 5),
          onTimeout: () {
            proc.kill(ProcessSignal.sigkill);
            return -1;
          },
        );
      });

      test('ping returns pong', () async {
        final r = await client.ping();
        expect(r, contains('pong'));
      });

      test('offer / answer / delete cycle round-trips', () async {
        const callId = 'interop-call-1';
        const sdp =
            'v=0\r\n'
            'o=- 1 1 IN IP4 127.0.0.1\r\n'
            's=-\r\n'
            'c=IN IP4 127.0.0.1\r\n'
            't=0 0\r\n'
            'm=audio 7000 RTP/AVP 0\r\n';

        final off = await client.offer(
          const OfferRequest(callId: callId, fromTag: 'A', sdp: sdp),
        );
        expect(off.sdp, contains('v=0'));

        final ans = await client.answer(
          const AnswerRequest(
            callId: callId,
            fromTag: 'A',
            toTag: 'B',
            sdp: sdp,
          ),
        );
        expect(ans.sdp, contains('v=0'));

        // Whether /calls lists the call depends on whether the engine
        // was built with a media plane — without --media-bind it's a
        // control-plane-only run, and the registry may evict calls
        // synchronously. The authoritative check is that DELETE
        // succeeds and the second DELETE is a no-op.
        final del1 = await client.deleteCall(callId);
        final del2 = await client.deleteCall(callId);
        expect(
          del2.deleted,
          isEmpty,
          reason: 'idempotent re-delete returns empty list',
        );
        // del1 may or may not echo the id depending on engine config.
        expect(del1.deleted, isA<List<String>>());
      });
    },
  );
}
