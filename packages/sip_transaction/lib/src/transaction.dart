import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'transaction_key.dart';

/// States across all four FSMs. Each transaction kind uses a subset
/// (see the per-kind docs).
enum TransactionState {
  /// INVITE client: Calling (request sent, no response yet).
  calling,

  /// Non-INVITE client and non-INVITE server: Trying (initial).
  trying,

  /// Provisional (1xx) received / sent.
  proceeding,

  /// Final response (non-2xx for INVITE, any final for non-INVITE)
  /// stored for retransmission; waiting for absorbing-stop timer.
  completed,

  /// INVITE server only: final response sent + ACK received; waiting
  /// for Timer I to mop up retransmitted ACKs.
  confirmed,

  /// INVITE server only (RFC 6026 §7.1): a 2xx was sent; retransmitted
  /// INVITEs are absorbed (the 2xx re-sent) until Timer L, instead of
  /// reaching the TU as new requests.
  accepted,

  /// Removed from the manager.
  terminated,
}

/// Callback used by both client and server transactions to push bytes
/// onto the wire. The implementation is supplied by the transaction
/// manager and ultimately calls into `SipTransport.send`.
typedef TransactionSend = void Function(Uint8List bytes, Endpoint destination);

/// What kind of [Transaction] we have. Useful for downcasts in the TU.
enum TransactionKind {
  inviteClient,
  nonInviteClient,
  inviteServer,
  nonInviteServer,
}

/// Events emitted by transactions to the Transaction User.
sealed class TransactionEvent {
  const TransactionEvent(this.transaction);
  final Transaction transaction;
}

/// 1xx received (client-side) or 1xx sent-and-being-tracked (server).
@immutable
final class ProvisionalResponseEvent extends TransactionEvent {
  const ProvisionalResponseEvent(super.transaction, this.response);
  final SipResponse response;
}

/// Final response (200-699) — client side.
@immutable
final class FinalResponseEvent extends TransactionEvent {
  const FinalResponseEvent(super.transaction, this.response);
  final SipResponse response;
}

/// Server-side: INVITE ACK matched and consumed.
@immutable
final class AckReceivedEvent extends TransactionEvent {
  const AckReceivedEvent(super.transaction, this.ack);
  final SipRequest ack;
}

/// Server-side: a retransmission of the original request was absorbed
/// while a final response is buffered (informational; the TU usually
/// does not need to act).
@immutable
final class RequestRetransmissionEvent extends TransactionEvent {
  const RequestRetransmissionEvent(super.transaction);
}

/// Timer B / F fired — transaction-level timeout. The TU should treat
/// this as a 408 for the original request.
@immutable
final class TransactionTimeoutEvent extends TransactionEvent {
  const TransactionTimeoutEvent(super.transaction);
}

/// The underlying transport reported a send failure.
@immutable
final class TransportFailureEvent extends TransactionEvent {
  const TransportFailureEvent(super.transaction, this.error);
  final Object error;
}

/// Transaction has moved to the [TransactionState.terminated] state
/// and can be released. The manager fires this last.
@immutable
final class TransactionTerminatedEvent extends TransactionEvent {
  const TransactionTerminatedEvent(super.transaction);
}

/// Common surface for all four FSMs.
abstract class Transaction {
  TransactionKind get kind;
  TransactionKey get key;
  TransactionState get state;
  Endpoint get remote;

  /// The TU may listen to [events] or pass a callback in the
  /// constructor — both are supported. Streams use a broadcast
  /// controller so late listeners only see events from now on.
  Stream<TransactionEvent> get events;

  bool get isTerminated => state == TransactionState.terminated;

  /// Force termination (e.g. shutdown). Idempotent.
  void terminate();
}

/// Client transactions are driven by responses arriving from the wire.
abstract class ClientTransaction extends Transaction {
  /// Called by the manager when a response with a matching key arrives.
  void receiveResponse(SipResponse response);
}

/// Server transactions are driven by responses produced by the TU and
/// (for INVITE) by ACKs / retransmissions from the wire.
abstract class ServerTransaction extends Transaction {
  /// TU asks the transaction layer to send a response. The transaction
  /// chooses whether to actually transmit (and remembers it for
  /// retransmissions).
  void sendResponse(SipResponse response, Uint8List bytes);

  /// Called by the manager when an inbound request matches this server
  /// transaction (either a retransmission of the original or, for
  /// INVITE, the ACK).
  void receiveRequest(SipRequest request, Uint8List bytes);
}
