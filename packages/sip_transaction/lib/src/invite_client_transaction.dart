import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';

import 'ack_builder.dart';
import 'timers.dart';
import 'transaction.dart';
import 'tx_base.dart';

/// INVITE client transaction FSM (RFC 3261 §17.1.1).
///
/// States used: Calling -> Proceeding -> Completed -> Terminated, or
/// Calling -> Proceeding -> Terminated (on 2xx).
final class InviteClientTransaction extends TxBase
    implements ClientTransaction {
  InviteClientTransaction({
    required super.key,
    required super.remote,
    required super.scheduler,
    required super.send,
    required this.request,
    required this.requestBytes,
    SipTimers timers = const SipTimers(),
    super.onTerminated,
  }) : _timers = timers {
    protectedState = TransactionState.calling;
  }

  final SipRequest request;
  final Uint8List requestBytes;
  final SipTimers _timers;

  Duration _timerAInterval = Duration.zero;

  @override
  TransactionKind get kind => TransactionKind.inviteClient;

  /// Send initial INVITE and arm Timers A and B.
  void start() {
    trySend(requestBytes, remote);
    if (!_timers.reliableTransport) {
      _timerAInterval = _timers.timerAInitial;
      _scheduleTimerA();
    }
    arm(_timers.sixtyFourT1, _onTimerB);
  }

  void _scheduleTimerA() {
    arm(_timerAInterval, () {
      if (protectedState != TransactionState.calling) return;
      trySend(requestBytes, remote);
      _timerAInterval *= 2;
      _scheduleTimerA();
    });
  }

  void _onTimerB() {
    if (protectedState == TransactionState.calling) {
      emit(TransactionTimeoutEvent(this));
      terminate();
    }
  }

  @override
  void receiveResponse(SipResponse response) {
    final code = response.statusCode;
    switch (protectedState) {
      case TransactionState.calling:
        if (code < 200) {
          protectedState = TransactionState.proceeding;
          emit(ProvisionalResponseEvent(this, response));
        } else if (code < 300) {
          emit(FinalResponseEvent(this, response));
          // 2xx: TU is responsible for sending ACK; transaction goes
          // straight to Terminated per §17.1.1.2.
          terminate();
        } else {
          _moveToCompleted(response);
        }
      case TransactionState.proceeding:
        if (code < 200) {
          emit(ProvisionalResponseEvent(this, response));
        } else if (code < 300) {
          emit(FinalResponseEvent(this, response));
          terminate();
        } else {
          _moveToCompleted(response);
        }
      case TransactionState.completed:
        if (code >= 300 && code <= 699) {
          // Retransmission of the final response: re-send ACK.
          _sendAck(response);
        }
      case TransactionState.terminated:
      case TransactionState.trying:
      case TransactionState.confirmed:
      case TransactionState.accepted:
        // Not applicable.
        break;
    }
  }

  void _moveToCompleted(SipResponse response) {
    emit(FinalResponseEvent(this, response));
    _sendAck(response);
    protectedState = TransactionState.completed;
    arm(_timers.timerD, terminate);
  }

  void _sendAck(SipResponse response) {
    final ack = buildNon2xxAck(request, response);
    trySend(ack, remote);
  }
}
