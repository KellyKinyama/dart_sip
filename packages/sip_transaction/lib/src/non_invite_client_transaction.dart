import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';

import 'timers.dart';
import 'transaction.dart';
import 'tx_base.dart';

/// Non-INVITE client transaction FSM (RFC 3261 §17.1.2).
final class NonInviteClientTransaction extends TxBase
    implements ClientTransaction {
  NonInviteClientTransaction({
    required super.key,
    required super.remote,
    required super.scheduler,
    required super.send,
    required this.requestBytes,
    SipTimers timers = const SipTimers(),
    super.onTerminated,
  }) : _timers = timers {
    protectedState = TransactionState.trying;
  }

  final Uint8List requestBytes;
  final SipTimers _timers;

  Duration _timerEInterval = Duration.zero;

  @override
  TransactionKind get kind => TransactionKind.nonInviteClient;

  void start() {
    trySend(requestBytes, remote);
    if (!_timers.reliableTransport) {
      _timerEInterval = _timers.timerEInitial;
      _scheduleTimerE();
    }
    arm(_timers.sixtyFourT1, _onTimerF);
  }

  void _scheduleTimerE() {
    arm(_timerEInterval, () {
      if (protectedState != TransactionState.trying &&
          protectedState != TransactionState.proceeding) {
        return;
      }
      trySend(requestBytes, remote);
      // §17.1.2.2: in Trying, double until T2; in Proceeding, fixed T2.
      if (protectedState == TransactionState.trying) {
        final doubled = _timerEInterval * 2;
        _timerEInterval = doubled > _timers.t2 ? _timers.t2 : doubled;
      } else {
        _timerEInterval = _timers.t2;
      }
      _scheduleTimerE();
    });
  }

  void _onTimerF() {
    if (protectedState == TransactionState.trying ||
        protectedState == TransactionState.proceeding) {
      emit(TransactionTimeoutEvent(this));
      terminate();
    }
  }

  @override
  void receiveResponse(SipResponse response) {
    final code = response.statusCode;
    switch (protectedState) {
      case TransactionState.trying:
        if (code < 200) {
          protectedState = TransactionState.proceeding;
          emit(ProvisionalResponseEvent(this, response));
        } else {
          _moveToCompleted(response);
        }
      case TransactionState.proceeding:
        if (code < 200) {
          emit(ProvisionalResponseEvent(this, response));
        } else {
          _moveToCompleted(response);
        }
      case TransactionState.completed:
      case TransactionState.terminated:
      case TransactionState.calling:
      case TransactionState.confirmed:
      case TransactionState.accepted:
        // Absorbed retransmissions / not applicable.
        break;
    }
  }

  void _moveToCompleted(SipResponse response) {
    emit(FinalResponseEvent(this, response));
    protectedState = TransactionState.completed;
    arm(_timers.timerK, terminate);
  }
}
