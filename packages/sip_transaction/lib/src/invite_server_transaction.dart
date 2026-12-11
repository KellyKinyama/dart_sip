import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';

import 'timers.dart';
import 'transaction.dart';
import 'tx_base.dart';

/// INVITE server transaction FSM (RFC 3261 §17.2.1, with RFC 6026's
/// Accepted state after a 2xx).
final class InviteServerTransaction extends TxBase
    implements ServerTransaction {
  InviteServerTransaction({
    required super.key,
    required super.remote,
    required super.scheduler,
    required super.send,
    required this.request,
    SipTimers timers = const SipTimers(),
    super.onTerminated,
  }) : _timers = timers {
    protectedState = TransactionState.proceeding;
  }

  /// The original INVITE request (used by the TU for response building).
  final SipRequest request;
  final SipTimers _timers;

  Uint8List? _lastResponseBytes;
  int _lastResponseCode = 0;
  Duration _timerGInterval = Duration.zero;

  @override
  TransactionKind get kind => TransactionKind.inviteServer;

  @override
  void sendResponse(SipResponse response, Uint8List bytes) {
    if (protectedState == TransactionState.terminated) return;
    final code = response.statusCode;
    if (protectedState == TransactionState.accepted) {
      // RFC 6026 §7.1: the TU's 2xx retransmissions go out; nothing else.
      if (code >= 200 && code < 300) {
        _lastResponseBytes = bytes;
        trySend(bytes, remote);
      }
      return;
    }
    _lastResponseBytes = bytes;
    _lastResponseCode = code;
    trySend(bytes, remote);

    if (code < 200) {
      // Stay in Proceeding (or move from Proceeding to Proceeding — same).
      protectedState = TransactionState.proceeding;
    } else if (code < 300) {
      // 2xx: Accepted (RFC 6026 §7.1) until Timer L. The ACK to a 2xx is
      // a transaction of its own; the TU handles it.
      protectedState = TransactionState.accepted;
      arm(_timers.sixtyFourT1, terminate);
    } else {
      // 300-699: → Completed, arm Timer G (unreliable only) and Timer H.
      protectedState = TransactionState.completed;
      if (!_timers.reliableTransport) {
        _timerGInterval = _timers.timerGInitial;
        _scheduleTimerG();
      }
      arm(_timers.sixtyFourT1, _onTimerH);
    }
  }

  void _scheduleTimerG() {
    arm(_timerGInterval, () {
      if (protectedState != TransactionState.completed) return;
      final last = _lastResponseBytes;
      if (last != null) trySend(last, remote);
      final doubled = _timerGInterval * 2;
      _timerGInterval = doubled > _timers.t2 ? _timers.t2 : doubled;
      _scheduleTimerG();
    });
  }

  void _onTimerH() {
    if (protectedState == TransactionState.completed) {
      // ACK never arrived.
      emit(TransactionTimeoutEvent(this));
      terminate();
    }
  }

  @override
  void receiveRequest(SipRequest request, Uint8List bytes) {
    final isAck = request.method == 'ACK';
    switch (protectedState) {
      case TransactionState.proceeding:
        if (isAck) {
          // ACK to a 2xx isn't matched here (we'd be terminated).
          // ACK arriving in Proceeding is anomalous; ignore.
          return;
        }
        // Retransmission of the original INVITE: re-send last response.
        emit(RequestRetransmissionEvent(this));
        final last = _lastResponseBytes;
        if (last != null) trySend(last, remote);
      case TransactionState.completed:
        if (isAck) {
          // → Confirmed; cancel G & H; arm Timer I.
          protectedState = TransactionState.confirmed;
          // Cancel G and H by replacing the timer set: simplest is to
          // mark via state — the timer callbacks already check state.
          arm(_timers.timerI, terminate);
          emit(AckReceivedEvent(this, request));
        } else {
          // Retransmission of the original INVITE: re-send last final.
          emit(RequestRetransmissionEvent(this));
          final last = _lastResponseBytes;
          if (last != null) trySend(last, remote);
        }
      case TransactionState.confirmed:
        // Absorb additional ACKs / retransmissions.
        if (!isAck) emit(RequestRetransmissionEvent(this));
      case TransactionState.accepted:
        // A retransmitted INVITE (its sender missed the 2xx): absorbed
        // and answered with the 2xx again; a stray ACK with the INVITE's
        // branch is absorbed too.
        if (isAck) return;
        emit(RequestRetransmissionEvent(this));
        final last = _lastResponseBytes;
        if (last != null) trySend(last, remote);
      case TransactionState.terminated:
      case TransactionState.calling:
      case TransactionState.trying:
        break;
    }
  }

  /// For testing / TU inspection.
  int get lastResponseCode => _lastResponseCode;
}
