/// Property tests for the four transaction FSMs.
///
/// For each FSM kind we run a deterministic random walk of valid TU /
/// network events and assert a small set of invariants after every
/// step and at the end. The point isn't to exercise specific RFC 3261
/// transitions (the existing unit tests do that) — it's to make sure
/// the FSMs are robust to any *legal* event ordering and that, no
/// matter what we throw at them, the scheduler drains cleanly and no
/// post-termination events leak.
///
/// Invariants enforced across all FSMs:
///   - at most one [TransactionTerminatedEvent], and if present it is
///     the LAST event in the stream;
///   - after [FakeScheduler.drain] the FSM is in
///     [TransactionState.terminated] with zero pending timers;
///
/// Additional invariants per kind:
///   - client: at most one [FinalResponseEvent], at most one
///     [TransactionTimeoutEvent];
///   - INVITE server: at most one [AckReceivedEvent].
@Tags(['fsm-property'])
library;

import 'dart:math';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:test/test.dart';

import 'fake_scheduler.dart';
import 'test_helpers.dart';

const _parser = SipParser();
const _timers = SipTimers();
const _sequencesPerFsm = 200;
const _stepsPerSequence = 12;

void main() {
  group('Transaction FSM property tests', () {
    test('InviteClientTransaction is robust to random valid events', () {
      for (var s = 0; s < _sequencesPerFsm; s++) {
        final r = Random(0x1C1E ^ s);
        final ctx = _ClientCtx.invite(seq: s);
        (ctx.tx as InviteClientTransaction).start();
        for (var i = 0; i < _stepsPerSequence; i++) {
          _stepInviteClient(ctx, r);
          _checkClientInvariants(ctx, label: 'invc#$s step$i');
        }
        ctx.scheduler.drain();
        _checkFinalInvariants(
          ctx.tx,
          ctx.scheduler,
          ctx.events,
          label: 'invc#$s final',
        );
      }
    });

    test('NonInviteClientTransaction is robust to random valid events', () {
      for (var s = 0; s < _sequencesPerFsm; s++) {
        final r = Random(0x2C2E ^ s);
        final ctx = _ClientCtx.nonInvite(seq: s);
        (ctx.tx as NonInviteClientTransaction).start();
        for (var i = 0; i < _stepsPerSequence; i++) {
          _stepNonInviteClient(ctx, r);
          _checkClientInvariants(ctx, label: 'nic#$s step$i');
        }
        ctx.scheduler.drain();
        _checkFinalInvariants(
          ctx.tx,
          ctx.scheduler,
          ctx.events,
          label: 'nic#$s final',
        );
      }
    });

    test('InviteServerTransaction is robust to random valid events', () {
      for (var s = 0; s < _sequencesPerFsm; s++) {
        final r = Random(0x3C3E ^ s);
        final ctx = _ServerCtx.invite(seq: s);
        for (var i = 0; i < _stepsPerSequence; i++) {
          _stepInviteServer(ctx, r);
          _checkServerInvariants(ctx, label: 'invs#$s step$i', isInvite: true);
        }
        // A well-behaved TU eventually answers or the manager shuts it
        // down. Force a final so the FSM can drain to terminated.
        _finalizeInviteServer(ctx);
        ctx.scheduler.drain();
        _checkFinalInvariants(
          ctx.tx,
          ctx.scheduler,
          ctx.events,
          label: 'invs#$s final',
        );
      }
    });

    test('NonInviteServerTransaction is robust to random valid events', () {
      for (var s = 0; s < _sequencesPerFsm; s++) {
        final r = Random(0x4C4E ^ s);
        final ctx = _ServerCtx.nonInvite(seq: s);
        for (var i = 0; i < _stepsPerSequence; i++) {
          _stepNonInviteServer(ctx, r);
          _checkServerInvariants(ctx, label: 'nis#$s step$i', isInvite: false);
        }
        _finalizeNonInviteServer(ctx);
        ctx.scheduler.drain();
        _checkFinalInvariants(
          ctx.tx,
          ctx.scheduler,
          ctx.events,
          label: 'nis#$s final',
        );
      }
    });
  });
}

// --------------------------- contexts ------------------------------

final class _ClientCtx {
  _ClientCtx._(this.tx, this.scheduler, this.events, this.request);

  factory _ClientCtx.invite({required int seq}) {
    final scheduler = FakeScheduler();
    final events = <TransactionEvent>[];
    final bytes = wire(buildInviteWire(branch: 'z9hG4bKpic$seq'));
    final req = _parser.parse(bytes) as SipRequest;
    final tx = InviteClientTransaction(
      key: TransactionKey.forRequest(req)!,
      remote: testRemote,
      scheduler: scheduler,
      send: (_, __) {},
      request: req,
      requestBytes: bytes,
      timers: _timers,
    );
    tx.events.listen(events.add);
    return _ClientCtx._(tx, scheduler, events, req);
  }

  factory _ClientCtx.nonInvite({required int seq}) {
    final scheduler = FakeScheduler();
    final events = <TransactionEvent>[];
    final bytes = wire(buildOptionsWire(branch: 'z9hG4bKpni$seq'));
    final req = _parser.parse(bytes) as SipRequest;
    final tx = NonInviteClientTransaction(
      key: TransactionKey.forRequest(req)!,
      remote: testRemote,
      scheduler: scheduler,
      send: (_, __) {},
      requestBytes: bytes,
      timers: _timers,
    );
    tx.events.listen(events.add);
    return _ClientCtx._(tx, scheduler, events, req);
  }

  final Transaction tx;
  final FakeScheduler scheduler;
  final List<TransactionEvent> events;
  final SipRequest request;
}

final class _ServerCtx {
  _ServerCtx._(this.tx, this.scheduler, this.events, this.request);

  factory _ServerCtx.invite({required int seq}) {
    final scheduler = FakeScheduler();
    final events = <TransactionEvent>[];
    final bytes = wire(buildInviteWire(branch: 'z9hG4bKpis$seq'));
    final req = _parser.parse(bytes) as SipRequest;
    final tx = InviteServerTransaction(
      key: TransactionKey.forRequest(req)!,
      remote: testRemote,
      scheduler: scheduler,
      send: (_, __) {},
      request: req,
      timers: _timers,
    );
    tx.events.listen(events.add);
    return _ServerCtx._(tx, scheduler, events, req);
  }

  factory _ServerCtx.nonInvite({required int seq}) {
    final scheduler = FakeScheduler();
    final events = <TransactionEvent>[];
    final bytes = wire(buildOptionsWire(branch: 'z9hG4bKpns$seq'));
    final req = _parser.parse(bytes) as SipRequest;
    final tx = NonInviteServerTransaction(
      key: TransactionKey.forRequest(req)!,
      remote: testRemote,
      scheduler: scheduler,
      send: (_, __) {},
      request: req,
      timers: _timers,
    );
    tx.events.listen(events.add);
    return _ServerCtx._(tx, scheduler, events, req);
  }

  final Transaction tx;
  final FakeScheduler scheduler;
  final List<TransactionEvent> events;
  final SipRequest request;
}

// --------------------------- step functions ------------------------

void _stepInviteClient(_ClientCtx ctx, Random r) {
  final tx = ctx.tx as InviteClientTransaction;
  switch (r.nextInt(5)) {
    case 0:
      tx.receiveResponse(_response(ctx.request, _pickProvisional(r), 'Try'));
    case 1:
      tx.receiveResponse(_response(ctx.request, 200, 'OK', toTag: 'srv'));
    case 2:
      tx.receiveResponse(
        _response(ctx.request, _pickNon2xxFinal(r), 'Nope', toTag: 'srv'),
      );
    case 3:
      ctx.scheduler.advance(_smallDelay(r));
    case 4:
      ctx.scheduler.advance(_largeDelay(r));
  }
}

void _stepNonInviteClient(_ClientCtx ctx, Random r) {
  final tx = ctx.tx as NonInviteClientTransaction;
  switch (r.nextInt(5)) {
    case 0:
      tx.receiveResponse(_response(ctx.request, _pickProvisional(r), 'Try'));
    case 1:
      tx.receiveResponse(_response(ctx.request, 200, 'OK', toTag: 'srv'));
    case 2:
      tx.receiveResponse(
        _response(ctx.request, _pickAnyFinal(r), 'Nope', toTag: 'srv'),
      );
    case 3:
      ctx.scheduler.advance(_smallDelay(r));
    case 4:
      ctx.scheduler.advance(_largeDelay(r));
  }
}

void _stepInviteServer(_ServerCtx ctx, Random r) {
  final tx = ctx.tx as InviteServerTransaction;
  switch (r.nextInt(6)) {
    case 0:
      // A well-behaved TU only emits new responses while still proceeding.
      if (tx.state != TransactionState.proceeding) break;
      final code = _pickProvisional(r);
      final resp = _response(ctx.request, code, 'Try');
      tx.sendResponse(
        resp,
        wire(buildResponseWire(ctx.request, status: code, reason: 'Try')),
      );
    case 1:
      if (tx.state != TransactionState.proceeding) break;
      final resp = _response(ctx.request, 200, 'OK', toTag: 'srv');
      tx.sendResponse(
        resp,
        wire(
          buildResponseWire(
            ctx.request,
            status: 200,
            reason: 'OK',
            toTag: 'srv',
          ),
        ),
      );
    case 2:
      if (tx.state != TransactionState.proceeding) break;
      final code = _pickNon2xxFinal(r);
      final resp = _response(ctx.request, code, 'Nope', toTag: 'srv');
      tx.sendResponse(
        resp,
        wire(
          buildResponseWire(
            ctx.request,
            status: code,
            reason: 'Nope',
            toTag: 'srv',
          ),
        ),
      );
    case 3:
      // INVITE retransmission.
      tx.receiveRequest(ctx.request, wire(buildInviteWire(branch: 'z9hG4bKx')));
    case 4:
      // ACK to a non-2xx final.
      final ackWire = _buildAckWire(ctx.request, toTag: 'srv');
      final ackBytes = wire(ackWire);
      final ack = _parser.parse(ackBytes) as SipRequest;
      tx.receiveRequest(ack, ackBytes);
    case 5:
      ctx.scheduler.advance(_smallDelay(r));
  }
}

void _stepNonInviteServer(_ServerCtx ctx, Random r) {
  final tx = ctx.tx as NonInviteServerTransaction;
  switch (r.nextInt(5)) {
    case 0:
      if (tx.state != TransactionState.trying &&
          tx.state != TransactionState.proceeding) {
        break;
      }
      final code = _pickProvisional(r);
      final resp = _response(ctx.request, code, 'Try');
      tx.sendResponse(
        resp,
        wire(buildResponseWire(ctx.request, status: code, reason: 'Try')),
      );
    case 1:
      if (tx.state != TransactionState.trying &&
          tx.state != TransactionState.proceeding) {
        break;
      }
      final code = _pickAnyFinal(r);
      final resp = _response(ctx.request, code, 'Done', toTag: 'srv');
      tx.sendResponse(
        resp,
        wire(
          buildResponseWire(
            ctx.request,
            status: code,
            reason: 'Done',
            toTag: 'srv',
          ),
        ),
      );
    case 2:
      // OPTIONS retransmission.
      tx.receiveRequest(
        ctx.request,
        wire(buildOptionsWire(branch: 'z9hG4bKopt')),
      );
    case 3:
      ctx.scheduler.advance(_smallDelay(r));
    case 4:
      ctx.scheduler.advance(_largeDelay(r));
  }
}

// --------------------------- invariants ----------------------------

void _checkClientInvariants(_ClientCtx ctx, {required String label}) {
  _commonInvariants(ctx.events, label: label);
  expect(
    ctx.events.whereType<FinalResponseEvent>().length,
    lessThanOrEqualTo(1),
    reason: '$label: at most one final response',
  );
  expect(
    ctx.events.whereType<TransactionTimeoutEvent>().length,
    lessThanOrEqualTo(1),
    reason: '$label: at most one timeout',
  );
}

void _checkServerInvariants(
  _ServerCtx ctx, {
  required String label,
  required bool isInvite,
}) {
  _commonInvariants(ctx.events, label: label);
  if (isInvite) {
    expect(
      ctx.events.whereType<AckReceivedEvent>().length,
      lessThanOrEqualTo(1),
      reason: '$label: at most one ACK',
    );
  }
}

void _commonInvariants(List<TransactionEvent> events, {required String label}) {
  final terminatedIndex = events.indexWhere(
    (e) => e is TransactionTerminatedEvent,
  );
  if (terminatedIndex >= 0) {
    expect(
      events.whereType<TransactionTerminatedEvent>().length,
      1,
      reason: '$label: exactly one terminated event',
    );
    expect(
      terminatedIndex,
      events.length - 1,
      reason:
          '$label: no events emitted after termination '
          '(saw ${events.skip(terminatedIndex + 1).map((e) => e.runtimeType).toList()})',
    );
  }
}

void _checkFinalInvariants(
  Transaction tx,
  FakeScheduler scheduler,
  List<TransactionEvent> events, {
  required String label,
}) {
  expect(
    tx.state,
    TransactionState.terminated,
    reason: '$label: drained FSM must be terminated',
  );
  expect(
    scheduler.pendingCount,
    0,
    reason: '$label: no pending timers after drain',
  );
  expect(
    events.whereType<TransactionTerminatedEvent>().length,
    1,
    reason: '$label: exactly one terminated event after drain',
  );
}

// --------------------------- helpers -------------------------------

int _pickProvisional(Random r) => const [100, 180, 181, 182, 183][r.nextInt(5)];
int _pickNon2xxFinal(Random r) =>
    const [300, 302, 400, 404, 408, 486, 500, 503, 603][r.nextInt(9)];
int _pickAnyFinal(Random r) => r.nextInt(2) == 0
    ? 200
    : const [400, 404, 408, 486, 500, 603][r.nextInt(6)];

Duration _smallDelay(Random r) =>
    Duration(milliseconds: const [50, 100, 250, 500, 1000, 2000][r.nextInt(6)]);
Duration _largeDelay(Random r) =>
    Duration(seconds: const [5, 10, 20, 32, 40, 60][r.nextInt(6)]);

SipResponse _response(
  SipRequest req,
  int code,
  String reason, {
  String? toTag,
}) {
  final w = buildResponseWire(req, status: code, reason: reason, toTag: toTag);
  return _parser.parse(wire(w)) as SipResponse;
}

void _finalizeInviteServer(_ServerCtx ctx) {
  final tx = ctx.tx as InviteServerTransaction;
  if (tx.state == TransactionState.proceeding) {
    final resp = _response(ctx.request, 200, 'OK', toTag: 'srv');
    tx.sendResponse(
      resp,
      wire(
        buildResponseWire(ctx.request, status: 200, reason: 'OK', toTag: 'srv'),
      ),
    );
  }
}

void _finalizeNonInviteServer(_ServerCtx ctx) {
  final tx = ctx.tx as NonInviteServerTransaction;
  if (tx.state == TransactionState.trying ||
      tx.state == TransactionState.proceeding) {
    final resp = _response(ctx.request, 200, 'OK', toTag: 'srv');
    tx.sendResponse(
      resp,
      wire(
        buildResponseWire(ctx.request, status: 200, reason: 'OK', toTag: 'srv'),
      ),
    );
  }
}

String _buildAckWire(SipRequest invite, {required String toTag}) {
  final via = invite.firstHeader('via')!.value();
  final from = invite.firstHeader('from')!.value();
  final toRaw = invite.firstHeader('to')!.value();
  final to = toRaw.contains(';tag=') ? toRaw : '$toRaw;tag=$toTag';
  final cseqVal = invite.firstHeader('cseq')!.value().trim();
  final cseqNum = cseqVal.split(RegExp(r'\s+')).first;
  return 'ACK ${invite.requestUri} SIP/2.0\r\n'
      'Via: $via\r\n'
      'Max-Forwards: 70\r\n'
      'To: $to\r\n'
      'From: $from\r\n'
      'Call-ID: ${invite.callId}\r\n'
      'CSeq: $cseqNum ACK\r\n'
      'Content-Length: 0\r\n'
      '\r\n';
}
