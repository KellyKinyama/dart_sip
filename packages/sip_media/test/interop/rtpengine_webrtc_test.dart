// W3 exit check: MediaAnchor's WebRTC defaults bridge a plain RTP phone
// and a DTLS-SRTP browser through the real rtpengine_dart. The browser
// is dart-webrtc's own DTLS and SRTP clients.
// ignore_for_file: implementation_imports
@Tags(['interop'])
@Timeout(Duration(seconds: 90))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pure_dart_webrtc/src/dtls/client/dtls_client.dart';
import 'package:pure_dart_webrtc/src/srtp/srtp_client.dart';
import 'package:sip_media/sip_media.dart';
import 'package:test/test.dart';

final _packageDir = Directory('../../../dart-webrtc/rtpengine_dart').absolute;
final _lo = InternetAddress.loopbackIPv4;

Future<int> _freePort() async {
  final s = await ServerSocket.bind(_lo, 0);
  final port = s.port;
  await s.close();
  return port;
}

Future<void> _settle([int ms = 200]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

int _portOf(String sdp) =>
    int.parse(RegExp(r'm=audio (\d+)').firstMatch(sdp)![1]!);

String? _attr(String sdp, String name) => RegExp(
      '^a=$name:(.*)\$',
      multiLine: true,
    ).firstMatch(sdp.replaceAll('\r', ''))?[1];

Uint8List _rtp(int seq, {int ssrc = 0x1234, int fill = 0x55}) {
  final p = ByteData(172)
    ..setUint8(0, 0x80)
    ..setUint16(2, seq)
    ..setUint32(4, seq * 160)
    ..setUint32(8, ssrc);
  return p.buffer.asUint8List()..fillRange(12, 172, fill);
}

void main() {
  final present =
      File('${_packageDir.path}/bin/rtpengine_dart.dart').existsSync();

  group(
    'MediaAnchor defaults with the real rtpengine_dart',
    skip: present ? null : 'rtpengine_dart not found at ${_packageDir.path}',
    () {
      late Process proc;
      late RtpengineClient client;
      late RawDatagramSocket phone;
      final phoneGot = <Datagram>[];

      setUpAll(() async {
        final port = await _freePort();
        proc = await Process.start(
            'dart',
            [
              'run',
              'bin/rtpengine_dart.dart',
              '--listen=127.0.0.1:$port',
              '--bind=127.0.0.1',
              '--port-min=48000',
              '--port-max=48099',
              '--log-level=WARNING',
            ],
            workingDirectory: _packageDir.path);
        unawaited(proc.stdout.drain<void>());
        unawaited(proc.stderr.drain<void>());
        client = RtpengineClient.http(
          baseUri: Uri.parse('http://127.0.0.1:$port'),
        );
        final deadline = DateTime.now().add(const Duration(seconds: 30));
        for (;;) {
          try {
            if ((await client.ping()).contains('pong')) break;
          } on Object {
            if (DateTime.now().isAfter(deadline)) rethrow;
            await _settle(100);
          }
        }
        phone = await RawDatagramSocket.bind(_lo, 0);
        phone.listen((e) {
          if (e != RawSocketEvent.read) return;
          Datagram? d;
          while ((d = phone.receive()) != null) {
            phoneGot.add(d!);
          }
        });
      });

      tearDownAll(() async {
        phone.close();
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

      test('a plain phone calls a browser, audio both ways', () async {
        final anchor = MediaAnchor(client: client);
        const callId = 'w3-exit';
        final toBrowser = utf8.decode(
          await anchor.anchorOffer(
            callId: callId,
            fromTag: 'phone',
            sdp: utf8.encode(
              'v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
              'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
              'm=audio ${phone.port} RTP/AVP 0\r\n'
              'a=rtpmap:0 PCMU/8000\r\n',
            ),
          ),
        );
        expect(toBrowser, contains(' UDP/TLS/RTP/SAVPF 0\r\n'));
        expect(_attr(toBrowser, 'fingerprint'), startsWith('sha-256 '));
        expect(_attr(toBrowser, 'setup'), 'actpass');
        expect(toBrowser, contains('a=ice-lite'));
        expect(toBrowser, contains('a=rtcp-mux'));

        // The browser answers as the DTLS client, with its certificate's
        // fingerprint (no ICE here: the anchor latches on its first
        // packet; ICE is tested in W1).
        final browserPort = _portOf(toBrowser);
        final dtls = DtlsClient(_lo, browserPort);
        final toPhone = utf8.decode(
          await anchor.anchorAnswer(
            callId: callId,
            fromTag: 'phone',
            toTag: 'browser',
            sdp: utf8.encode(
              'v=0\r\no=- 7 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
              'a=group:BUNDLE 0\r\n'
              'm=audio 9 UDP/TLS/RTP/SAVPF 0\r\nc=IN IP4 0.0.0.0\r\n'
              'a=mid:0\r\na=setup:active\r\na=rtcp-mux\r\n'
              'a=fingerprint:${dtls.fingerprint}\r\n'
              'a=rtpmap:0 PCMU/8000\r\n',
            ),
          ),
        );
        // Back in the phone's own terms.
        expect(toPhone, contains(' RTP/AVP 0\r\n'));
        for (final a in [
          'fingerprint',
          'setup',
          'rtcp-mux',
          'ice-',
          'group',
          'candidate',
        ]) {
          expect(toPhone, isNot(contains('a=$a')), reason: a);
        }

        await dtls.connect().timeout(const Duration(seconds: 20));
        final srtp = SRTPClient.wrap(
          socket: dtls.socket,
          remote: _lo,
          remotePort: browserPort,
          subscribeToSocket: false,
        );
        final browserGot = <SrtpPacket>[];
        final sub = srtp.packets.listen(browserGot.add);
        dtls.onApplicationDatagram = srtp.handleDatagram;
        await srtp.initialize(dtls.exportKeyingMaterial(56));
        addTearDown(() async {
          await sub.cancel();
          await dtls.close();
          await anchor.tearDown(callId);
        });

        // Paced: Windows drops back-to-back sends on a raw socket.
        for (var i = 1; i <= 5; i++) {
          await srtp.sendRtpBytes(_rtp(i, fill: 0x31));
          await _settle(5);
          phone.send(_rtp(i, ssrc: 0x99, fill: 0x42), _lo, _portOf(toPhone));
          await _settle(5);
        }
        await _settle();
        expect([
          for (final d in phoneGot) d.data
        ], [
          for (var i = 1; i <= 5; i++) _rtp(i, fill: 0x31),
        ]);
        expect(browserGot, hasLength(5));
        expect(browserGot.first.packet.header.ssrc, 0x99);
        expect(browserGot.first.packet.payload, everyElement(0x42));
      });
    },
  );
}
