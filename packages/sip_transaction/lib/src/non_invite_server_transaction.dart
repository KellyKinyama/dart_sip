import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';

import 'timers.dart';
import 'transaction.dart';
import 'tx_base.dart';

/// Non-INVITE server transaction FSM (RFC 3261 §17.2.2).
final class NonInviteServerTransaction extends TxBase
    implements ServerTransaction {
  NonInviteServerTransaction({
    required super.key,
    required super.remote,
    required super.scheduler,
    required super.send,
    required this.request,
    SipTimers timers = const SipTimers(),
    super.onTerminated,
  }) : _timers = timers {
    protectedState = TransactionState.trying;
  }

  final SipRequest request;
  final SipTimers _timers;
  Uint8List? _lastResponseBytes;

  @override
  TransactionKind get kind => TransactionKind.nonInviteServer;

  @override
  void sendResponse(SipResponse response, Uint8List bytes) {
    if (protectedState == TransactionState.terminated ||
        protectedState == TransactionState.completed) {
      // Once a final response was sent, no further responses are sent.
      return;
    }
    final code = response.statusCode;
    _lastResponseBytes = bytes;
    trySend(bytes, remote);

    if (code < 200) {
      protectedState = TransactionState.proceeding;
    } else {
      protectedState = TransactionState.completed;
      arm(_timers.timerJ, terminate);
    }
  }

  @override
  void receiveRequest(SipRequest request, Uint8List bytes) {
    // Non-INVITE has no ACK; any matching request here is a
    // retransmission of the original.
    switch (protectedState) {
      case TransactionState.trying:
        // No response yet to retransmit; just absorb.
        emit(RequestRetransmissionEvent(this));
      case TransactionState.proceeding:
      case TransactionState.completed:
        emit(RequestRetransmissionEvent(this));
        final last = _lastResponseBytes;
        if (last != null) trySend(last, remote);
      case TransactionState.terminated:
      case TransactionState.calling:
      case TransactionState.confirmed:
      case TransactionState.accepted:
        break;
    }
  }
}
