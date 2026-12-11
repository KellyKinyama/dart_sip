import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:test/test.dart';

import 'fake_scheduler.dart';
import 'test_helpers.dart';

const _parser = SipParser();
const SipTimers _timers = SipTimers();

void main() {
  group('InviteServerTransaction', () {
    late FakeScheduler scheduler;
    late List<Uint8List> sent;
    late List<TransactionEvent> events;
    late InviteServerTransaction tx;
    late SipRequest invite;

    setUp(() {
      scheduler = FakeScheduler();
      sent = <Uint8List>[];
      events = <TransactionEvent>[];
      final bytes = wire(buildInviteWire(branch: 'z9hG4bKis1'));
      invite = _parser.parse(bytes) as SipRequest;
      tx = InviteServerTransaction(
        key: TransactionKey.forRequest(invite)!,
        remote: testRemote,
        scheduler: scheduler,
        send: (b, _) => sent.add(b),
        request: invite,
        timers: _timers,
      );
      tx.events.listen(events.add);
    });

    test('starts in Proceeding', () {
      expect(tx.state, TransactionState.proceeding);
    });

    test('1xx response stays in Proceeding and is sent', () {
      final ringing =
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
      tx.sendResponse(
        ringing,
        wire(
          buildResponseWire(invite, status: 180, reason: 'Ringing', toTag: 'b'),
        ),
      );
      expect(tx.state, TransactionState.proceeding);
      expect(sent, hasLength(1));
    });

    test('2xx → Accepted: retransmitted INVITEs get the 2xx again, '
        'until Timer L (RFC 6026)', () {
      final okBytes = wire(
        buildResponseWire(invite, status: 200, reason: 'OK', toTag: 'b'),
      );
      tx.sendResponse(_parser.parse(okBytes) as SipResponse, okBytes);
      expect(tx.state, TransactionState.accepted);
      expect(sent, hasLength(1));

      // The caller missed the 200 and retransmits its INVITE.
      tx.receiveRequest(invite, wire(buildInviteWire(branch: 'z9hG4bKis1')));
      expect(sent, hasLength(2));
      expect(sent.last, okBytes);
      expect(events.whereType<RequestRetransmissionEvent>(), hasLength(1));
      // The TU's own 2xx retransmission goes out; a late 4xx doesn't.
      tx.sendResponse(_parser.parse(okBytes) as SipResponse, okBytes);
      final busy = wire(
        buildResponseWire(invite, status: 486, reason: 'Busy', toTag: 'b'),
      );
      tx.sendResponse(_parser.parse(busy) as SipResponse, busy);
      expect(sent, hasLength(3));

      scheduler.advance(_timers.sixtyFourT1);
      expect(tx.state, TransactionState.terminated);
    });

    test('Non-2xx final → Completed; Timer G retransmits up to T2', () {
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
      final busyBytes = wire(
        buildResponseWire(invite, status: 486, reason: 'Busy Here', toTag: 'b'),
      );
      tx.sendResponse(busy, busyBytes);
      expect(tx.state, TransactionState.completed);
      expect(sent, hasLength(1));
      scheduler.advance(const Duration(milliseconds: 500));
      expect(sent, hasLength(2));
      scheduler.advance(const Duration(seconds: 1));
      expect(sent, hasLength(3));
      scheduler.advance(const Duration(seconds: 2));
      expect(sent, hasLength(4));
      // Now interval is capped at T2 = 4s.
      scheduler.advance(const Duration(seconds: 4));
      expect(sent, hasLength(5));
    });

    test('ACK in Completed → Confirmed, Timer I → Terminated', () {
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
      tx.sendResponse(
        busy,
        wire(
          buildResponseWire(
            invite,
            status: 486,
            reason: 'Busy Here',
            toTag: 'b',
          ),
        ),
      );
      expect(tx.state, TransactionState.completed);
      // Build an ACK with the matching branch.
      final ackBytes = wire(
        'ACK ${invite.requestUri} SIP/2.0\r\n'
        'Via: SIP/2.0/UDP 10.0.0.1:5060;branch=z9hG4bKis1\r\n'
        'Max-Forwards: 70\r\n'
        'To: <${invite.requestUri}>;tag=b\r\n'
        'From: <sip:alice@10.0.0.1>;tag=a\r\n'
        'Call-ID: call-1\r\n'
        'CSeq: 1 ACK\r\n'
        'Content-Length: 0\r\n\r\n',
      );
      final ack = _parser.parse(ackBytes) as SipRequest;
      tx.receiveRequest(ack, ackBytes);
      expect(tx.state, TransactionState.confirmed);
      expect(events.whereType<AckReceivedEvent>(), hasLength(1));
      // Timer I = T4 = 5s
      scheduler.advance(const Duration(seconds: 5));
      expect(tx.state, TransactionState.terminated);
    });

    test('Timer H fires Timeout when no ACK arrives in Completed', () {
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
      tx.sendResponse(
        busy,
        wire(
          buildResponseWire(
            invite,
            status: 486,
            reason: 'Busy Here',
            toTag: 'b',
          ),
        ),
      );
      scheduler.advance(const Duration(seconds: 32));
      expect(events.whereType<TransactionTimeoutEvent>(), hasLength(1));
      expect(tx.state, TransactionState.terminated);
    });

    test('Retransmitted INVITE in Completed re-sends final response', () {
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
      tx.sendResponse(
        busy,
        wire(
          buildResponseWire(
            invite,
            status: 486,
            reason: 'Busy Here',
            toTag: 'b',
          ),
        ),
      );
      sent.clear();
      tx.receiveRequest(invite, wire(buildInviteWire(branch: 'z9hG4bKis1')));
      expect(sent, hasLength(1));
    });
  });

  group('NonInviteServerTransaction', () {
    late FakeScheduler scheduler;
    late List<Uint8List> sent;
    late NonInviteServerTransaction tx;
    late SipRequest options;

    setUp(() {
      scheduler = FakeScheduler();
      sent = <Uint8List>[];
      final bytes = wire(buildOptionsWire(branch: 'z9hG4bKnis1'));
      options = _parser.parse(bytes) as SipRequest;
      tx = NonInviteServerTransaction(
        key: TransactionKey.forRequest(options)!,
        remote: testRemote,
        scheduler: scheduler,
        send: (b, _) => sent.add(b),
        request: options,
        timers: _timers,
      );
    });

    test('starts in Trying', () {
      expect(tx.state, TransactionState.trying);
    });

    test('1xx moves to Proceeding', () {
      final r100 =
          _parser.parse(
                wire(buildResponseWire(options, status: 100, reason: 'Trying')),
              )
              as SipResponse;
      tx.sendResponse(
        r100,
        wire(buildResponseWire(options, status: 100, reason: 'Trying')),
      );
      expect(tx.state, TransactionState.proceeding);
      expect(sent, hasLength(1));
    });

    test('Final response → Completed; Timer J → Terminated', () {
      final r200 =
          _parser.parse(
                wire(buildResponseWire(options, status: 200, reason: 'OK')),
              )
              as SipResponse;
      tx.sendResponse(
        r200,
        wire(buildResponseWire(options, status: 200, reason: 'OK')),
      );
      expect(tx.state, TransactionState.completed);
      scheduler.advance(const Duration(seconds: 32));
      expect(tx.state, TransactionState.terminated);
    });

    test('Retransmitted request in Completed re-sends final', () {
      final r200 =
          _parser.parse(
                wire(buildResponseWire(options, status: 200, reason: 'OK')),
              )
              as SipResponse;
      tx.sendResponse(
        r200,
        wire(buildResponseWire(options, status: 200, reason: 'OK')),
      );
      sent.clear();
      tx.receiveRequest(options, wire(buildOptionsWire(branch: 'z9hG4bKnis1')));
      expect(sent, hasLength(1));
    });

    test('Further sendResponse after Completed is ignored', () {
      final r200 =
          _parser.parse(
                wire(buildResponseWire(options, status: 200, reason: 'OK')),
              )
              as SipResponse;
      tx.sendResponse(
        r200,
        wire(buildResponseWire(options, status: 200, reason: 'OK')),
      );
      sent.clear();
      tx.sendResponse(
        r200,
        wire(buildResponseWire(options, status: 200, reason: 'OK')),
      );
      expect(sent, isEmpty);
    });
  });
}
