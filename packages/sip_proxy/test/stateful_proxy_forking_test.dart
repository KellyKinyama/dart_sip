import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_proxy/sip_proxy.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

void main() {
  group('StatefulProxy forking (RFC 3261 §16.7)', () {
    late _FakeScheduler scheduler;
    late List<_Sent> sent;
    late TransactionManager manager;
    late Endpoint proxyEp;
    late Endpoint uacEp;
    late Endpoint uasA;
    late Endpoint uasB;
    late Endpoint uasC;
    const parser = SipParser();

    setUp(() {
      scheduler = _FakeScheduler();
      sent = <_Sent>[];
      proxyEp = _ep('127.0.0.1', 5060);
      uacEp = _ep('127.0.0.1', 6001);
      uasA = _ep('127.0.0.1', 7001);
      uasB = _ep('127.0.0.1', 7002);
      uasC = _ep('127.0.0.1', 7003);
      manager = TransactionManager(
        scheduler: scheduler,
        send: (bytes, dest) => sent.add(_Sent(bytes, dest)),
      );
    });

    StatefulProxy forkingProxy({
      required List<Endpoint> targets,
      Duration timerC = const Duration(minutes: 3),
      ForkingMode mode = ForkingMode.parallel,
    }) => StatefulProxy(
      localEndpoint: proxyEp,
      transactionManager: manager,
      resolveTargets: (uri) async => targets,
      forkingMode: mode,
      timerC: timerC,
    );

    InboundSipMessage inbound(String wire, Endpoint source) {
      final msg = parser.parse(_wire(wire));
      return InboundSipMessage(
        message: msg,
        source: source,
        local: proxyEp,
        receivedAt: DateTime.now(),
      );
    }

    test('fans an INVITE out to all targets with unique branches', () async {
      final proxy = forkingProxy(targets: [uasA, uasB, uasC]);
      await proxy.handleInbound(
        inbound(_invite(branch: 'z9hG4bK-uac-fork-1'), uacEp),
      );
      expect(sent, hasLength(3));
      final branches = <String>{};
      final destinations = <Endpoint>{};
      for (final s in sent) {
        final req = parser.parse(s.bytes) as SipRequest;
        expect(req.method, 'INVITE');
        branches.add(req.parseVias().first.branch!);
        destinations.add(s.destination);
      }
      expect(branches, hasLength(3), reason: 'unique branches per fork');
      expect(destinations, {uasA, uasB, uasC});
    });

    test('first 2xx wins; other branches receive CANCEL', () async {
      final proxy = forkingProxy(targets: [uasA, uasB]);
      await proxy.handleInbound(
        inbound(_invite(branch: 'z9hG4bK-uac-fork-2'), uacEp),
      );
      expect(sent, hasLength(2));
      final fwdA =
          parser.parse(sent.firstWhere((s) => s.destination == uasA).bytes)
              as SipRequest;
      final fwdB =
          parser.parse(sent.firstWhere((s) => s.destination == uasB).bytes)
              as SipRequest;
      sent.clear();

      // Branch A answers 200 OK first.
      await proxy.handleInbound(
        inbound(_response(fwdA, 200, 'OK', toTag: 'a'), uasA),
      );

      // Expect: 200 relayed to UAC, and a CANCEL toward uasB.
      final relayed = sent.where(
        (s) => s.destination == uacEp && _isResponse(s.bytes),
      );
      expect(relayed, hasLength(1));
      expect(
        (parser.parse(relayed.first.bytes) as SipResponse).statusCode,
        200,
      );

      final cancels = sent.where(
        (s) => s.destination == uasB && !_isResponse(s.bytes),
      );
      expect(cancels, hasLength(1), reason: 'CANCEL fan-out to losing branch');
      final cancelReq = parser.parse(cancels.first.bytes) as SipRequest;
      expect(cancelReq.method, 'CANCEL');
      expect(
        cancelReq.parseVias().first.branch,
        fwdB.parseVias().first.branch,
        reason: 'CANCEL must share the branch of the original INVITE',
      );
    });

    test('all branches fail: lowest class wins (404 beats 500)', () async {
      final proxy = forkingProxy(targets: [uasA, uasB]);
      await proxy.handleInbound(
        inbound(_invite(branch: 'z9hG4bK-uac-fork-3'), uacEp),
      );
      final fwdA =
          parser.parse(sent.firstWhere((s) => s.destination == uasA).bytes)
              as SipRequest;
      final fwdB =
          parser.parse(sent.firstWhere((s) => s.destination == uasB).bytes)
              as SipRequest;
      sent.clear();

      // Branch A → 500. Wait for ACK absorption; nothing forwarded yet.
      await proxy.handleInbound(
        inbound(_response(fwdA, 500, 'Server Error', toTag: 'a'), uasA),
      );
      // The proxy MUST send an ACK on the failed INVITE client tx,
      // but it must NOT yet forward upstream (B still pending).
      final upstreamSoFar = sent.where(
        (s) => s.destination == uacEp && _isResponse(s.bytes),
      );
      expect(
        upstreamSoFar,
        isEmpty,
        reason: 'wait for all branches before best-of',
      );

      sent.clear();
      await proxy.handleInbound(
        inbound(_response(fwdB, 404, 'Not Found', toTag: 'b'), uasB),
      );
      final upstream = sent.where(
        (s) => s.destination == uacEp && _isResponse(s.bytes),
      );
      expect(upstream, hasLength(1));
      expect(
        (parser.parse(upstream.first.bytes) as SipResponse).statusCode,
        404,
        reason: 'class 4xx beats class 5xx',
      );
    });

    test('6xx commits immediately and CANCELs remaining branches', () async {
      final proxy = forkingProxy(targets: [uasA, uasB]);
      await proxy.handleInbound(
        inbound(_invite(branch: 'z9hG4bK-uac-fork-4'), uacEp),
      );
      final fwdA =
          parser.parse(sent.firstWhere((s) => s.destination == uasA).bytes)
              as SipRequest;
      sent.clear();

      // Branch A returns 603 Decline.
      await proxy.handleInbound(
        inbound(_response(fwdA, 603, 'Decline', toTag: 'a'), uasA),
      );

      // Upstream got the 603; branch B got a CANCEL.
      final relayed = sent.where(
        (s) => s.destination == uacEp && _isResponse(s.bytes),
      );
      expect(relayed, hasLength(1));
      expect(
        (parser.parse(relayed.first.bytes) as SipResponse).statusCode,
        603,
      );
      final cancels = sent.where(
        (s) => s.destination == uasB && !_isResponse(s.bytes),
      );
      expect(cancels, hasLength(1));
    });

    test('upstream CANCEL fans out to every pending branch', () async {
      const branch = 'z9hG4bK-uac-fork-cancel';
      final proxy = forkingProxy(targets: [uasA, uasB, uasC]);
      await proxy.handleInbound(inbound(_invite(branch: branch), uacEp));
      sent.clear();

      await proxy.handleInbound(inbound(_cancel(branch: branch), uacEp));

      // 200 OK to CANCEL downstream + one CANCEL per pending branch.
      final downstreamReplies = sent.where(
        (s) => s.destination == uacEp && _isResponse(s.bytes),
      );
      expect(downstreamReplies, hasLength(1));
      expect(
        (parser.parse(downstreamReplies.first.bytes) as SipResponse).statusCode,
        200,
      );
      final perTarget = <Endpoint, int>{};
      for (final s in sent) {
        if (s.destination == uacEp) continue;
        if (_isResponse(s.bytes)) continue;
        final m = parser.parse(s.bytes) as SipRequest;
        if (m.method != 'CANCEL') continue;
        perTarget[s.destination] = (perTarget[s.destination] ?? 0) + 1;
      }
      expect(perTarget[uasA], 1);
      expect(perTarget[uasB], 1);
      expect(perTarget[uasC], 1);
    });

    test(
      '401 aggregation merges WWW-Authenticate from every 401 branch',
      () async {
        final proxy = forkingProxy(targets: [uasA, uasB]);
        await proxy.handleInbound(
          inbound(_invite(branch: 'z9hG4bK-uac-fork-auth1'), uacEp),
        );
        final fwdA =
            parser.parse(sent.firstWhere((s) => s.destination == uasA).bytes)
                as SipRequest;
        final fwdB =
            parser.parse(sent.firstWhere((s) => s.destination == uasB).bytes)
                as SipRequest;
        sent.clear();

        await proxy.handleInbound(
          inbound(
            _response(
              fwdA,
              401,
              'Unauthorized',
              toTag: 'a',
              extraHeaders: {
                'WWW-Authenticate': ['Digest realm="A", nonce="n-a"'],
              },
            ),
            uasA,
          ),
        );
        await proxy.handleInbound(
          inbound(
            _response(
              fwdB,
              401,
              'Unauthorized',
              toTag: 'b',
              extraHeaders: {
                'WWW-Authenticate': ['Digest realm="B", nonce="n-b"'],
              },
            ),
            uasB,
          ),
        );

        final relayed = sent
            .where((s) => s.destination == uacEp && _isResponse(s.bytes))
            .toList();
        expect(relayed, hasLength(1));
        final resp = parser.parse(relayed.single.bytes) as SipResponse;
        expect(resp.statusCode, 401);
        final auths = resp
            .headersOf('www-authenticate')
            .map((h) => h.value())
            .toList();
        expect(auths, hasLength(2));
        expect(auths.any((v) => v.contains('realm="A"')), isTrue);
        expect(auths.any((v) => v.contains('realm="B"')), isTrue);
      },
    );

    test(
      '401 aggregation also pulls Proxy-Authenticate from 407 branches',
      () async {
        final proxy = forkingProxy(targets: [uasA, uasB, uasC]);
        await proxy.handleInbound(
          inbound(_invite(branch: 'z9hG4bK-uac-fork-auth2'), uacEp),
        );
        final fwdA =
            parser.parse(sent.firstWhere((s) => s.destination == uasA).bytes)
                as SipRequest;
        final fwdB =
            parser.parse(sent.firstWhere((s) => s.destination == uasB).bytes)
                as SipRequest;
        final fwdC =
            parser.parse(sent.firstWhere((s) => s.destination == uasC).bytes)
                as SipRequest;
        sent.clear();

        await proxy.handleInbound(
          inbound(
            _response(
              fwdA,
              401,
              'Unauthorized',
              toTag: 'a',
              extraHeaders: {
                'WWW-Authenticate': ['Digest realm="home", nonce="n-home"'],
              },
            ),
            uasA,
          ),
        );
        await proxy.handleInbound(
          inbound(
            _response(
              fwdB,
              407,
              'Proxy Authentication Required',
              toTag: 'b',
              extraHeaders: {
                'Proxy-Authenticate': ['Digest realm="edge", nonce="n-edge"'],
              },
            ),
            uasB,
          ),
        );
        // A non-auth 4xx — must NOT contribute any auth headers and must
        // not override the 401 winner.
        await proxy.handleInbound(
          inbound(
            _response(
              fwdC,
              404,
              'Not Found',
              toTag: 'c',
              extraHeaders: {
                'WWW-Authenticate': ['Digest realm="poison"'],
              },
            ),
            uasC,
          ),
        );

        final relayed = sent
            .where((s) => s.destination == uacEp && _isResponse(s.bytes))
            .toList();
        expect(relayed, hasLength(1));
        final resp = parser.parse(relayed.single.bytes) as SipResponse;
        expect(resp.statusCode, 401, reason: '401 < 404 < 407 by code');
        final www = resp
            .headersOf('www-authenticate')
            .map((h) => h.value())
            .toList();
        final proxy407 = resp
            .headersOf('proxy-authenticate')
            .map((h) => h.value())
            .toList();
        expect(www, hasLength(1));
        expect(www.single, contains('realm="home"'));
        expect(proxy407, hasLength(1));
        expect(proxy407.single, contains('realm="edge"'));
        expect(
          www.any((v) => v.contains('poison')),
          isFalse,
          reason: 'non-401/407 responses must not contribute',
        );
      },
    );

    test(
      'serial: advances through the queue on each failure until 2xx',
      () async {
        final proxy = forkingProxy(
          targets: [uasA, uasB, uasC],
          mode: ForkingMode.serial,
        );
        await proxy.handleInbound(
          inbound(_invite(branch: 'z9hG4bK-uac-serial-1'), uacEp),
        );
        // Only branch A should be in flight.
        expect(sent.where((s) => !_isResponse(s.bytes)), hasLength(1));
        expect(sent.single.destination, uasA);
        final fwdA = parser.parse(sent.single.bytes) as SipRequest;
        sent.clear();

        await proxy.handleInbound(
          inbound(_response(fwdA, 404, 'Not Found', toTag: 'a'), uasA),
        );
        expect(
          sent.where((s) => s.destination == uacEp && _isResponse(s.bytes)),
          isEmpty,
          reason: 'serial advance must not forward intermediate failures',
        );
        final invToB = sent.where(
          (s) => s.destination == uasB && !_isResponse(s.bytes),
        );
        expect(invToB, hasLength(1));
        final fwdB = parser.parse(invToB.single.bytes) as SipRequest;
        sent.clear();

        await proxy.handleInbound(
          inbound(_response(fwdB, 500, 'Server Error', toTag: 'b'), uasB),
        );
        final invToC = sent.where(
          (s) => s.destination == uasC && !_isResponse(s.bytes),
        );
        expect(invToC, hasLength(1));
        final fwdC = parser.parse(invToC.single.bytes) as SipRequest;
        sent.clear();

        await proxy.handleInbound(
          inbound(_response(fwdC, 200, 'OK', toTag: 'c'), uasC),
        );
        final relayed = sent
            .where((s) => s.destination == uacEp && _isResponse(s.bytes))
            .toList();
        expect(relayed, hasLength(1));
        expect(
          (parser.parse(relayed.single.bytes) as SipResponse).statusCode,
          200,
        );
      },
    );

    test(
      'serial: 6xx commits immediately; remaining targets never tried',
      () async {
        final proxy = forkingProxy(
          targets: [uasA, uasB, uasC],
          mode: ForkingMode.serial,
        );
        await proxy.handleInbound(
          inbound(_invite(branch: 'z9hG4bK-uac-serial-6xx'), uacEp),
        );
        final fwdA =
            parser.parse(sent.firstWhere((s) => s.destination == uasA).bytes)
                as SipRequest;
        sent.clear();

        await proxy.handleInbound(
          inbound(_response(fwdA, 603, 'Decline', toTag: 'a'), uasA),
        );

        final relayed = sent.where(
          (s) => s.destination == uacEp && _isResponse(s.bytes),
        );
        expect(relayed, hasLength(1));
        expect(
          (parser.parse(relayed.first.bytes) as SipResponse).statusCode,
          603,
        );
        final invitesToB = sent.where(
          (s) => s.destination == uasB && !_isResponse(s.bytes),
        );
        final invitesToC = sent.where(
          (s) => s.destination == uasC && !_isResponse(s.bytes),
        );
        expect(invitesToB, isEmpty);
        expect(invitesToC, isEmpty);
      },
    );

    test(
      'serial: upstream CANCEL drops the queue and cancels current branch',
      () async {
        const branch = 'z9hG4bK-uac-serial-cancel';
        final proxy = forkingProxy(
          targets: [uasA, uasB, uasC],
          mode: ForkingMode.serial,
        );
        await proxy.handleInbound(inbound(_invite(branch: branch), uacEp));
        final fwdA =
            parser.parse(sent.firstWhere((s) => s.destination == uasA).bytes)
                as SipRequest;
        sent.clear();

        await proxy.handleInbound(inbound(_cancel(branch: branch), uacEp));
        final cancelsToA = sent
            .where((s) => s.destination == uasA && !_isResponse(s.bytes))
            .toList();
        expect(cancelsToA, hasLength(1));
        expect(
          (parser.parse(cancelsToA.single.bytes) as SipRequest).method,
          'CANCEL',
        );
        expect(
          sent.where((s) => s.destination == uasB || s.destination == uasC),
          isEmpty,
        );
        sent.clear();

        await proxy.handleInbound(
          inbound(_response(fwdA, 487, 'Request Terminated', toTag: 'a'), uasA),
        );
        expect(
          sent.where((s) => s.destination == uasB || s.destination == uasC),
          isEmpty,
          reason: 'serial queue must not auto-advance after upstream CANCEL',
        );
      },
    );

    test('redirect: 302 Contact list spawns new branches (parallel)',
        () async {
      final proxy = StatefulProxy(
        localEndpoint: proxyEp,
        transactionManager: manager,
        followRedirects: true,
        resolveTargets: (uri) async {
          if (uri.user == 'bob') return [uasA];
          if (uri.user == 'alice-home') return [uasB];
          if (uri.user == 'alice-work') return [uasC];
          return const [];
        },
      );
      await proxy.handleInbound(
        inbound(_invite(branch: 'z9hG4bK-uac-redir-1'), uacEp),
      );
      final fwdA = parser.parse(
        sent.firstWhere((s) => s.destination == uasA).bytes,
      ) as SipRequest;
      sent.clear();

      await proxy.handleInbound(
        inbound(
          _response(fwdA, 302, 'Moved Temporarily', toTag: 'a', extraHeaders: {
            'Contact': [
              '<sip:alice-home@uas.test:7002>;q=0.7',
              '<sip:alice-work@uas.test:7003>;q=0.4',
            ],
          }),
          uasA,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      final invitesToB =
          sent.where((s) => s.destination == uasB && !_isResponse(s.bytes));
      final invitesToC =
          sent.where((s) => s.destination == uasC && !_isResponse(s.bytes));
      expect(invitesToB, hasLength(1));
      expect(invitesToC, hasLength(1));
      final fwdB = parser.parse(invitesToB.single.bytes) as SipRequest;
      final fwdC = parser.parse(invitesToC.single.bytes) as SipRequest;
      expect(fwdB.requestUri, 'sip:alice-home@uas.test:7002');
      expect(fwdC.requestUri, 'sip:alice-work@uas.test:7003');
      expect(fwdB.parseVias().first.branch, contains('.r1.'));
      expect(fwdC.parseVias().first.branch, contains('.r1.'));
      expect(
        sent.where((s) => s.destination == uacEp && _isResponse(s.bytes)),
        isEmpty,
      );

      sent.clear();
      await proxy.handleInbound(
        inbound(_response(fwdB, 200, 'OK', toTag: 'b'), uasB),
      );
      final relayed = sent
          .where((s) => s.destination == uacEp && _isResponse(s.bytes))
          .toList();
      expect(relayed, hasLength(1));
      expect((parser.parse(relayed.single.bytes) as SipResponse).statusCode,
          200);
      final cancelsToC =
          sent.where((s) => s.destination == uasC && !_isResponse(s.bytes));
      expect(cancelsToC, hasLength(1));
    });

    test('redirect: serial mode tries highest-q first, then next on failure',
        () async {
      final proxy = StatefulProxy(
        localEndpoint: proxyEp,
        transactionManager: manager,
        followRedirects: true,
        forkingMode: ForkingMode.serial,
        resolveTargets: (uri) async {
          if (uri.user == 'bob') return [uasA];
          if (uri.user == 'alice-home') return [uasB];
          if (uri.user == 'alice-work') return [uasC];
          return const [];
        },
      );
      await proxy.handleInbound(
        inbound(_invite(branch: 'z9hG4bK-uac-redir-2'), uacEp),
      );
      final fwdA = parser.parse(
        sent.firstWhere((s) => s.destination == uasA).bytes,
      ) as SipRequest;
      sent.clear();

      await proxy.handleInbound(
        inbound(
          _response(fwdA, 302, 'Moved Temporarily', toTag: 'a', extraHeaders: {
            'Contact': [
              '<sip:alice-work@uas.test:7003>;q=0.3',
              '<sip:alice-home@uas.test:7002>;q=0.9',
            ],
          }),
          uasA,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      final outbound = sent.where((s) {
        if (_isResponse(s.bytes)) return false;
        final m = parser.parse(s.bytes) as SipRequest;
        return m.method == 'INVITE';
      }).toList();
      expect(outbound, hasLength(1));
      expect(outbound.single.destination, uasB);
      final fwdB = parser.parse(outbound.single.bytes) as SipRequest;
      sent.clear();

      await proxy.handleInbound(
        inbound(_response(fwdB, 404, 'Not Found', toTag: 'b'), uasB),
      );
      final invToC =
          sent.where((s) => s.destination == uasC && !_isResponse(s.bytes));
      expect(invToC, hasLength(1));
      final fwdC = parser.parse(invToC.single.bytes) as SipRequest;
      sent.clear();

      await proxy.handleInbound(
        inbound(_response(fwdC, 200, 'OK', toTag: 'c'), uasC),
      );
      final relayed = sent
          .where((s) => s.destination == uacEp && _isResponse(s.bytes))
          .toList();
      expect(relayed, hasLength(1));
      expect((parser.parse(relayed.single.bytes) as SipResponse).statusCode,
          200);
    });

    test('redirect: hop cap commits the 3xx after maxRedirects', () async {
      final proxy = StatefulProxy(
        localEndpoint: proxyEp,
        transactionManager: manager,
        followRedirects: true,
        maxRedirects: 2,
        resolveTargets: (uri) async {
          switch (uri.user) {
            case 'bob':
              return [uasA];
            case 'hop1':
              return [uasB];
            case 'hop2':
              return [uasC];
          }
          return const [];
        },
      );
      await proxy.handleInbound(
        inbound(_invite(branch: 'z9hG4bK-uac-redir-cap'), uacEp),
      );
      final fwdA = parser.parse(
        sent.firstWhere((s) => s.destination == uasA).bytes,
      ) as SipRequest;
      sent.clear();

      await proxy.handleInbound(
        inbound(
          _response(fwdA, 302, 'Moved', toTag: 'a', extraHeaders: {
            'Contact': ['<sip:hop1@uas.test:7002>'],
          }),
          uasA,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      final fwdB = parser.parse(
        sent.firstWhere((s) => s.destination == uasB).bytes,
      ) as SipRequest;
      sent.clear();

      await proxy.handleInbound(
        inbound(
          _response(fwdB, 302, 'Moved', toTag: 'b', extraHeaders: {
            'Contact': ['<sip:hop2@uas.test:7003>'],
          }),
          uasB,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      final fwdC = parser.parse(
        sent.firstWhere((s) => s.destination == uasC).bytes,
      ) as SipRequest;
      sent.clear();

      // Third 302 must NOT spawn a recursion (cap=2 hops consumed),
      // and must be committed upstream as best-of.
      await proxy.handleInbound(
        inbound(
          _response(fwdC, 302, 'Moved', toTag: 'c', extraHeaders: {
            'Contact': ['<sip:nobody@uas.test:7099>'],
          }),
          uasC,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      final relayed = sent
          .where((s) => s.destination == uacEp && _isResponse(s.bytes))
          .toList();
      expect(relayed, hasLength(1));
      expect((parser.parse(relayed.single.bytes) as SipResponse).statusCode,
          302);
      expect(
        sent.where(
          (s) => !_isResponse(s.bytes) && s.destination.port == 7099,
        ),
        isEmpty,
      );
    });

    test('Timer C fires a CANCEL when a branch produces no final', () async {
      final proxy = forkingProxy(
        targets: [uasA],
        timerC: const Duration(seconds: 5),
      );
      await proxy.handleInbound(
        inbound(_invite(branch: 'z9hG4bK-uac-fork-tc'), uacEp),
      );
      final fwdA =
          parser.parse(sent.firstWhere((s) => s.destination == uasA).bytes)
              as SipRequest;
      sent.clear();

      // Branch sends 180 Ringing (resets Timer C to a fresh 5s).
      await proxy.handleInbound(
        inbound(_response(fwdA, 180, 'Ringing', toTag: 'a'), uasA),
      );
      sent.clear();

      // Drive virtual time past the reset Timer C.
      scheduler.advance(const Duration(seconds: 6));
      await Future<void>.delayed(Duration.zero);

      final cancels = sent.where(
        (s) => s.destination == uasA && !_isResponse(s.bytes),
      );
      expect(cancels, isNotEmpty, reason: 'Timer C must CANCEL the branch');
      final cancelReq = parser.parse(cancels.first.bytes) as SipRequest;
      expect(cancelReq.method, 'CANCEL');
      expect(cancelReq.parseVias().first.branch, fwdA.parseVias().first.branch);
    });
  });
}

// ---------------- helpers ----------------

bool _isResponse(Uint8List bytes) =>
    bytes.length >= 4 &&
    bytes[0] == 0x53 &&
    bytes[1] == 0x49 &&
    bytes[2] == 0x50 &&
    bytes[3] == 0x2F;

Uint8List _wire(String s) => Uint8List.fromList(utf8.encode(s));

Endpoint _ep(String host, int port) => Endpoint(
  address: InternetAddress(host),
  port: port,
  protocol: TransportProtocol.udp,
);

String _invite({required String branch}) =>
    'INVITE sip:bob@uas.test:7001 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:6001;branch=$branch\r\n'
    'Max-Forwards: 70\r\n'
    'To: <sip:bob@uas.test:7001>\r\n'
    'From: <sip:alice@uac.test>;tag=a\r\n'
    'Call-ID: c-$branch\r\n'
    'CSeq: 1 INVITE\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

String _cancel({required String branch}) =>
    'CANCEL sip:bob@uas.test:7001 SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:6001;branch=$branch\r\n'
    'Max-Forwards: 70\r\n'
    'To: <sip:bob@uas.test:7001>\r\n'
    'From: <sip:alice@uac.test>;tag=a\r\n'
    'Call-ID: c-$branch\r\n'
    'CSeq: 1 CANCEL\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

String _response(
  SipRequest req,
  int status,
  String reason, {
  required String toTag,
  Map<String, List<String>> extraHeaders = const {},
}) {
  final viaLines = StringBuffer();
  for (final h in req.headersOf('via')) {
    viaLines.write('Via: ${h.value()}\r\n');
  }
  final toValue = req.firstHeader('to')!.value();
  final toFinal = toValue.contains(';tag=') ? toValue : '$toValue;tag=$toTag';
  final extras = StringBuffer();
  extraHeaders.forEach((name, values) {
    for (final v in values) {
      extras.write('$name: $v\r\n');
    }
  });
  return 'SIP/2.0 $status $reason\r\n'
      '$viaLines'
      'From: ${req.firstHeader('from')!.value()}\r\n'
      'To: $toFinal\r\n'
      'Call-ID: ${req.callId}\r\n'
      'CSeq: ${req.firstHeader('cseq')!.value()}\r\n'
      '$extras'
      'Content-Length: 0\r\n'
      '\r\n';
}

class _Sent {
  _Sent(this.bytes, this.destination);
  final Uint8List bytes;
  final Endpoint destination;

  @override
  String toString() =>
      '_Sent(${bytes.length}B -> ${destination.address.address}:${destination.port})';
}

/// Inline copy of the FakeScheduler used by sibling proxy tests.
final class _FakeScheduler implements Scheduler {
  Duration _now = Duration.zero;
  int _seq = 0;
  final List<_FakeTask> _tasks = <_FakeTask>[];

  Duration get now => _now;
  UnmodifiableListView<Duration> get pendingDelays {
    final live = _tasks.where((t) => !t.cancelled).toList()..sort(_cmp);
    return UnmodifiableListView(live.map((t) => t.fireAt - _now).toList());
  }

  @override
  ScheduledTask schedule(Duration delay, void Function() callback) {
    final t = _FakeTask(_now + delay, _seq++, callback);
    _tasks.add(t);
    return t;
  }

  void advance(Duration delta) {
    final target = _now + delta;
    while (true) {
      _tasks.removeWhere((t) => t.cancelled);
      _tasks.sort(_cmp);
      if (_tasks.isEmpty || _tasks.first.fireAt > target) break;
      final next = _tasks.removeAt(0);
      _now = next.fireAt;
      next.fire();
    }
    _now = target;
  }

  static int _cmp(_FakeTask a, _FakeTask b) {
    final c = a.fireAt.compareTo(b.fireAt);
    return c != 0 ? c : a.seq.compareTo(b.seq);
  }
}

final class _FakeTask implements ScheduledTask {
  _FakeTask(this.fireAt, this.seq, this.callback);
  final Duration fireAt;
  final int seq;
  final void Function() callback;
  var cancelled = false;

  void fire() {
    if (cancelled) return;
    callback();
  }

  @override
  void cancel() => cancelled = true;

  @override
  bool get isCancelled => cancelled;
}
