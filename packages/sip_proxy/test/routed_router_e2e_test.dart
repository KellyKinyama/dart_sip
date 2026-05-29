@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_route/sip_route.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

void main() {
  group('RoutedRouter end-to-end over UDP', () {
    late UdpSipTransport uac;
    late UdpSipTransport proxyTransport;
    late UdpSipTransport uas;
    late SipProxyRunner runner;
    late Directory scriptDir;
    late File scriptFile;
    late ScriptHotLoader loader;

    setUp(() async {
      uac = UdpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      proxyTransport = UdpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      uas = UdpSipTransport(
        bindAddress: InternetAddress.loopbackIPv4,
        bindPort: 0,
      );
      await uac.start();
      await proxyTransport.start();
      await uas.start();

      scriptDir = await Directory.systemTemp.createTemp('sip_route_e2e_');
      scriptFile = File('${scriptDir.path}/routes.cfg');
      await scriptFile.writeAsString(
        'default {\n'
        '  set_header("X-Tenant", "gold");\n'
        '  forward("127.0.0.1", ${uas.localEndpoint.port});\n'
        '}\n',
      );
      loader = await ScriptHotLoader.manual(scriptFile.path);

      runner = SipProxyRunner(
        transport: proxyTransport,
        router: RoutedRouter.fromProvider(
          provider: loader.holder.provider,
          localEndpoint: proxyTransport.localEndpoint,
        ),
      );
      await runner.start();
    });

    tearDown(() async {
      await runner.stop();
      await uac.close();
      await proxyTransport.close();
      await uas.close();
      await loader.close();
      try {
        await scriptDir.delete(recursive: true);
      } on FileSystemException {
        // Windows handles; ignore.
      }
    });

    test(
      'script-driven forward + SetHeader reaches UAS with rewrite',
      () async {
        final uasReceived = Completer<InboundSipMessage>();
        uas.incoming.listen((m) {
          if (!uasReceived.isCompleted) uasReceived.complete(m);
        });

        final invite = _buildInvite(
          targetHost: '127.0.0.1',
          targetPort: uas.localEndpoint.port,
          fromPort: uac.localEndpoint.port,
        );
        await uac.send(utf8.encode(invite), proxyTransport.localEndpoint);

        final got = await uasReceived.future.timeout(
          const Duration(seconds: 2),
        );
        final req = got.message as SipRequest;
        expect(req.method, 'INVITE');
        expect(req.firstHeader('x-tenant')!.value(), 'gold');
        // Proxy stamped its Via and decremented MF.
        final vias = req.parseVias();
        expect(vias.length, 2);
        expect(vias.first.port, proxyTransport.localEndpoint.port);
        expect(req.firstHeader('max-forwards')!.value().trim(), '69');
        expect(got.source.port, proxyTransport.localEndpoint.port);
      },
    );

    test(
      'hot-swapping the script changes the forwarding behaviour live',
      () async {
        // First INVITE: default rule forwards to UAS.
        final first = Completer<InboundSipMessage>();
        late StreamSubscription<InboundSipMessage> sub;
        sub = uas.incoming.listen((m) {
          if (!first.isCompleted) first.complete(m);
        });

        await uac.send(
          utf8.encode(
            _buildInvite(
              targetHost: '127.0.0.1',
              targetPort: uas.localEndpoint.port,
              fromPort: uac.localEndpoint.port,
            ),
          ),
          proxyTransport.localEndpoint,
        );
        await first.future.timeout(const Duration(seconds: 2));
        await sub.cancel();

        // Swap the script so INVITE now gets 403 Forbidden instead of forward.
        await scriptFile.writeAsString('default { reply(403, "swapped"); }\n');
        await loader.reloadNow();

        final uacReply = Completer<InboundSipMessage>();
        uac.incoming.listen((m) {
          if (!uacReply.isCompleted) uacReply.complete(m);
        });

        await uac.send(
          utf8.encode(
            _buildInvite(
              targetHost: '127.0.0.1',
              targetPort: uas.localEndpoint.port,
              fromPort: uac.localEndpoint.port,
            ),
          ),
          proxyTransport.localEndpoint,
        );
        final resp =
            (await uacReply.future.timeout(const Duration(seconds: 2))).message
                as SipResponse;
        expect(resp.statusCode, 403);
        expect(resp.reasonPhrase, 'swapped');
      },
    );
  });
}

int _seq = 0;
String _branch() =>
    'z9hG4bK-${DateTime.now().microsecondsSinceEpoch}-${_seq++}';

String _buildInvite({
  required String targetHost,
  required int targetPort,
  required int fromPort,
  int maxForwards = 70,
}) =>
    'INVITE sip:bob@$targetHost:$targetPort SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:$fromPort;branch=${_branch()};rport\r\n'
    'Max-Forwards: $maxForwards\r\n'
    'To: <sip:bob@$targetHost:$targetPort>\r\n'
    'From: <sip:alice@127.0.0.1:$fromPort>;tag=uac-${_seq++}\r\n'
    'Call-ID: call-${DateTime.now().microsecondsSinceEpoch}-${_seq++}\r\n'
    'CSeq: 1 INVITE\r\n'
    'Content-Length: 0\r\n'
    '\r\n';
