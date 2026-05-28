import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:test/test.dart';

import 'fake_scheduler.dart';
import 'test_helpers.dart';

const _parser = SipParser();
const SipTimers _timers = SipTimers(); // T1=500ms

void main() {
  group('InviteClientTransaction', () {
    late FakeScheduler scheduler;
    late List<Uint8List> sent;
    late List<TransactionEvent> events;
    late InviteClientTransaction tx;
    late SipRequest invite;
    late Uint8List inviteBytes;

    setUp(() {
      scheduler = FakeScheduler();
      sent = <Uint8List>[];
      events = <TransactionEvent>[];
      inviteBytes = wire(buildInviteWire(branch: 'z9hG4bKic1'));
      invite = _parser.parse(inviteBytes) as SipRequest;
      tx = InviteClientTransaction(
        key: TransactionKey.forRequest(invite)!,
        remote: testRemote,
        scheduler: scheduler,
        send: (b, _) => sent.add(b),
        request: invite,
        requestBytes: inviteBytes,
        timers: _timers,
      );
      tx.events.listen(events.add);
    });

    test('sends the request on start and arms retransmit + timeout', () {
      tx.start();
      expect(sent, hasLength(1));
      expect(tx.state, TransactionState.calling);
    });

    test('retransmits on Timer A with doubling intervals', () {
      tx.start();
      // T1, 2T1, 4T1, 8T1, ...
      scheduler.advance(const Duration(milliseconds: 500));
      expect(sent, hasLength(2));
      scheduler.advance(const Duration(seconds: 1));
      expect(sent, hasLength(3));
      scheduler.advance(const Duration(seconds: 2));
      expect(sent, hasLength(4));
    });

    test('Timer B fires Timeout after 64*T1', () {
      tx.start();
      scheduler.advance(const Duration(seconds: 32));
      expect(events.whereType<TransactionTimeoutEvent>(), hasLength(1));
      expect(tx.state, TransactionState.terminated);
    });

    test('1xx moves to Proceeding and emits ProvisionalResponseEvent', () {
      tx.start();
      final resp =
          _parser.parse(
                wire(
                  buildResponseWire(
                    invite,
                    status: 180,
                    reason: 'Ringing',
                    toTag: 'b',
                  ),
                ),
              )
              as SipResponse;
      tx.receiveResponse(resp);
      expect(tx.state, TransactionState.proceeding);
      expect(events.whereType<ProvisionalResponseEvent>(), hasLength(1));
    });

    test('2xx terminates immediately without ACK', () {
      tx.start();
      sent.clear();
      final ok =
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
              as SipResponse;
      tx.receiveResponse(ok);
      expect(events.whereType<FinalResponseEvent>(), hasLength(1));
      expect(tx.state, TransactionState.terminated);
      expect(sent, isEmpty, reason: '2xx ACK is the TU\'s responsibility');
    });

    test(
      'non-2xx final sends ACK, enters Completed, then Timer D terminates',
      () {
        tx.start();
        sent.clear();
        final busy =
            _parser.parse(
                  wire(
                    buildResponseWire(
                      invite,
                      status: 486,
                      reason: 'Busy Here',
                      toTag: 'b',
                    ),
                  ),
                )
                as SipResponse;
        tx.receiveResponse(busy);
        expect(sent, hasLength(1), reason: 'ACK to non-2xx');
        expect(tx.state, TransactionState.completed);
        // Retransmission of the same final response: re-send ACK.
        tx.receiveResponse(busy);
        expect(sent, hasLength(2));
        scheduler.advance(const Duration(seconds: 32));
        expect(tx.state, TransactionState.terminated);
      },
    );
  });

  group('NonInviteClientTransaction', () {
    late FakeScheduler scheduler;
    late List<Uint8List> sent;
    late List<TransactionEvent> events;
    late NonInviteClientTransaction tx;
    late SipRequest options;
    late Uint8List optBytes;

    setUp(() {
      scheduler = FakeScheduler();
      sent = <Uint8List>[];
      events = <TransactionEvent>[];
      optBytes = wire(buildOptionsWire(branch: 'z9hG4bKnic1'));
      options = _parser.parse(optBytes) as SipRequest;
      tx = NonInviteClientTransaction(
        key: TransactionKey.forRequest(options)!,
        remote: testRemote,
        scheduler: scheduler,
        send: (b, _) => sent.add(b),
        requestBytes: optBytes,
        timers: _timers,
      );
      tx.events.listen(events.add);
    });

    test('Timer E doubles up to T2, then stays at T2', () {
      tx.start();
      expect(sent, hasLength(1));
      // T1=500ms -> 1s -> 2s -> 4s (=T2) -> 4s -> 4s ...
      scheduler.advance(const Duration(milliseconds: 500));
      expect(sent, hasLength(2));
      scheduler.advance(const Duration(seconds: 1));
      expect(sent, hasLength(3));
      scheduler.advance(const Duration(seconds: 2));
      expect(sent, hasLength(4));
      scheduler.advance(const Duration(seconds: 4));
      expect(sent, hasLength(5));
      scheduler.advance(const Duration(seconds: 4));
      expect(sent, hasLength(6));
    });

    test('1xx moves to Proceeding and subsequent Timer E uses T2', () {
      tx.start();
      sent.clear();
      final r100 =
          _parser.parse(
                wire(buildResponseWire(options, status: 100, reason: 'Trying')),
              )
              as SipResponse;
      tx.receiveResponse(r100);
      expect(tx.state, TransactionState.proceeding);
      // Next retransmission interval should be T2 (4s) regardless of
      // where Timer E was before — we won't try to time-travel through
      // the prior schedule, just advance T2 and observe at least one
      // retransmit in the next 4s window.
      // The scheduled E was at the prior interval (T1 here, since none
      // had fired yet); fire it manually with a single advance:
      scheduler.advance(const Duration(milliseconds: 500));
      // After this point the FSM should be re-scheduling at T2.
      sent.clear();
      scheduler.advance(const Duration(seconds: 4));
      expect(sent, hasLength(1));
      scheduler.advance(const Duration(seconds: 4));
      expect(sent, hasLength(2));
    });

    test('Final response moves to Completed; Timer K then terminates', () {
      tx.start();
      final r200 =
          _parser.parse(
                wire(buildResponseWire(options, status: 200, reason: 'OK')),
              )
              as SipResponse;
      tx.receiveResponse(r200);
      expect(tx.state, TransactionState.completed);
      expect(events.whereType<FinalResponseEvent>(), hasLength(1));
      scheduler.advance(const Duration(seconds: 5)); // T4 = 5s
      expect(tx.state, TransactionState.terminated);
    });

    test('Timer F fires Timeout at 64*T1 with no response', () {
      tx.start();
      scheduler.advance(const Duration(seconds: 32));
      expect(events.whereType<TransactionTimeoutEvent>(), hasLength(1));
      expect(tx.state, TransactionState.terminated);
    });
  });
}
