import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_transport/sip_transport.dart';

/// What a [Router] decided to do with an inbound message.
sealed class RoutingAction {
  const RoutingAction();
}

/// Send [bytes] to [destination] (a forwarded request or relayed
/// response).
@immutable
final class ForwardAction extends RoutingAction {
  const ForwardAction({required this.bytes, required this.destination});

  final Uint8List bytes;
  final Endpoint destination;

  @override
  String toString() => 'Forward(${bytes.length}B -> $destination)';
}

/// Send a locally-generated response back to [destination].
@immutable
final class ReplyAction extends RoutingAction {
  const ReplyAction({
    required this.bytes,
    required this.destination,
    required this.statusCode,
  });

  final Uint8List bytes;
  final Endpoint destination;
  final int statusCode;

  @override
  String toString() => 'Reply($statusCode, ${bytes.length}B -> $destination)';
}

/// Discard the message; [reason] is for logging only.
@immutable
final class DropAction extends RoutingAction {
  const DropAction(this.reason);

  final String reason;

  @override
  String toString() => 'Drop($reason)';
}

/// Fan out a single inbound request to multiple parallel downstream
/// branches (RFC 3261 §16.7). The stateful proxy aggregates the
/// branch responses and forwards the best one upstream.
@immutable
final class ForkAction extends RoutingAction {
  const ForkAction({required this.branches});

  final List<ForkBranch> branches;

  @override
  String toString() => 'Fork(${branches.length} branches)';
}

/// One leg of a [ForkAction] — the wire-ready request bytes for that
/// branch (Via already stamped with a per-branch unique branch param)
/// and the next-hop endpoint.
@immutable
final class ForkBranch {
  const ForkBranch({required this.bytes, required this.destination});

  final Uint8List bytes;
  final Endpoint destination;
}
