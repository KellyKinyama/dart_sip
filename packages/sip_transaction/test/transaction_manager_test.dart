import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

import 'fake_scheduler.dart';
import 'test_helpers.dart';

const _parser = SipParser();

void main() {
  group('TransactionManager', () {
    late FakeScheduler scheduler;
    late List<(Uint8List, Endpoint)> sent;
    late TransactionManager mgr;
    late List<InboundSipMessage> newServerRequests;

    setUp(() {
      scheduler = FakeScheduler();
      sent = <(Uint8List, Endpoint)>[];
      newServerRequests = <InboundSipMessage>[];
      mgr = TransactionManager(
        scheduler: scheduler,
        send: (b, d) => sent.add((b, d)),
        onNewServerRequest: newServerRequests.add,
      );
    });

    test('startInviteClient registers + sends + matches the response', () {
      final bytes = wire(buildInviteWire(branch: 'z9hG4bKm1'));
      final invite = _parser.parse(bytes) as SipRequest;
      final tx = mgr.startInviteClient(
        request: invite,
        requestBytes: bytes,
        destination: testRemote,
      );
      expect(mgr.activeCount, 1);
      expect(sent, hasLength(1));

      // Response routing.
      final inbound = InboundSipMessage(
        message: _parser.parse(
          wire(
            buildResponseWire(
              invite,
              status: 180,
              reason: 'Ringing',
              toTag: 'b',
            ),
          ),
        ),
        source: testRemote,
        local: testLocal,
        receivedAt: DateTime.now(),
      );
      final absorbed = mgr.handle(inbound);
      expect(absorbed, isTrue);
      expect(tx.state, TransactionState.proceeding);
    });

    test('unmatched new request triggers onNewServerRequest hook', () {
      final bytes = wire(buildInviteWire(branch: 'z9hG4bKsrv1'));
      final invite = _parser.parse(bytes) as SipRequest;
      final inbound = InboundSipMessage(
        message: invite,
        source: testRemote,
        local: testLocal,
        receivedAt: DateTime.now(),
      );
      final absorbed = mgr.handle(inbound);
      expect(absorbed, isFalse);
      expect(newServerRequests, hasLength(1));

      // TU creates the server tx.
      final stx = mgr.createServerTransaction(invite, inbound.source);
      expect(stx, isA<InviteServerTransaction>());
      expect(mgr.activeCount, 1);

      // Retransmitted INVITE now matches the server tx.
      final absorbed2 = mgr.handle(inbound);
      expect(absorbed2, isTrue);
      expect(newServerRequests, hasLength(1), reason: 'no second hook');
    });

    test('terminated transactions are removed from the table', () {
      final bytes = wire(buildInviteWire(branch: 'z9hG4bKterm'));
      final invite = _parser.parse(bytes) as SipRequest;
      final tx = mgr.startInviteClient(
        request: invite,
        requestBytes: bytes,
        destination: testRemote,
      );
      expect(mgr.activeCount, 1);
      // 2xx terminates an INVITE client tx immediately.
      tx.receiveResponse(
        _parser.parse(
              wire(
                buildResponseWire(
                  invite,
                  status: 200,
                  reason: 'OK',
                  toTag: 'b',
                ),
              ),
            )
            as SipResponse,
      );
      expect(tx.state, TransactionState.terminated);
      expect(mgr.activeCount, 0);
    });

    test('TLS/TCP/WS transactions never retransmit, UDP ones do', () {
      final tls = Endpoint(
        address: testRemote.address,
        port: 5061,
        protocol: TransportProtocol.tls,
      );
      int sentTo(Endpoint ep) => sent.where((s) => s.$2 == ep).length;
      void answer407(Endpoint from, String branch) {
        final bytes = wire(buildInviteWire(branch: branch));
        final invite = _parser.parse(bytes) as SipRequest;
        final stx = mgr.createServerTransaction(invite, from);
        final rsp = wire(
          buildResponseWire(invite, status: 407, reason: 'Auth', toTag: 't'),
        );
        stx.sendResponse(_parser.parse(rsp) as SipResponse, rsp);
      }

      answer407(tls, 'z9hG4bKrel1');
      answer407(testRemote, 'z9hG4bKrel2');
      final tlsClient = wire(buildOptionsWire(branch: 'z9hG4bKrel3'));
      mgr.startNonInviteClient(
        request: _parser.parse(tlsClient) as SipRequest,
        requestBytes: tlsClient,
        destination: tls,
      );
      scheduler.advance(const Duration(seconds: 2));

      expect(sentTo(tls), 2, reason: 'the 407 and the OPTIONS, once each');
      expect(sentTo(testRemote), greaterThan(1), reason: 'Timer G on UDP');
      expect(mgr.timersFor(tls).reliableTransport, isTrue);
      expect(mgr.timersFor(testRemote).reliableTransport, isFalse);
    });

    test('shutdown terminates all active transactions', () async {
      final i1 = wire(buildInviteWire(branch: 'z9hG4bKsh1'));
      final i2 = wire(buildOptionsWire(branch: 'z9hG4bKsh2'));
      mgr.startInviteClient(
        request: _parser.parse(i1) as SipRequest,
        requestBytes: i1,
        destination: testRemote,
      );
      mgr.startNonInviteClient(
        request: _parser.parse(i2) as SipRequest,
        requestBytes: i2,
        destination: testRemote,
      );
      expect(mgr.activeCount, 2);
      await mgr.shutdown();
      expect(mgr.activeCount, 0);
    });
  });
}
