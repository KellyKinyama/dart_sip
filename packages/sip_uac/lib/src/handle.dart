import 'dart:async';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transport/sip_transport.dart';

import 'request_ctx.dart';

/// Operations the [UacRequestHandle] / [UacInviteHandle] need from
/// the runner that owns them. Concrete runners (simple and
/// transactional) implement this so handles stay portable.
abstract interface class UacRunnerOps {
  Future<void> sendDialogAck(
    UacInviteHandle handle, {
    List<int> body,
    String? contentType,
  });

  Future<void> sendCancel(UacInviteHandle handle);
}

/// Per-transaction handle for an outbound request. Use [responses] to
/// observe each incoming response (1xx, then exactly one ≥ 200) and
/// [finalResponse] to await the final outcome.
base class UacRequestHandle {
  UacRequestHandle(this._ops, this.ctx);

  final UacRunnerOps _ops;

  /// Materialised request — bytes, parsed message, transaction key.
  final UacRequestCtx ctx;

  final StreamController<SipResponse> _responses =
      StreamController<SipResponse>.broadcast();
  final Completer<SipResponse> _final = Completer<SipResponse>();

  String get method => ctx.method;
  String get branch => ctx.branch;
  String get callId => ctx.callId;
  Endpoint get destination => ctx.destination;
  Uint8List get requestBytes => ctx.bytes;

  Stream<SipResponse> get responses => _responses.stream;
  Future<SipResponse> get finalResponse => _final.future;

  /// Used by runners to push a response to subscribers.
  void emit(SipResponse rsp) {
    if (!_responses.isClosed) _responses.add(rsp);
  }

  /// Used by runners to mark the transaction complete with a final
  /// response (the first one seen with status ≥ 200, or a synthesised
  /// 408 on transaction timeout).
  void complete(SipResponse rsp) {
    if (!_final.isCompleted) _final.complete(rsp);
    unawaited(_responses.close());
  }

  /// Used by runners to mark the transaction failed (e.g. transport
  /// send failure).
  void fail(Object error, [StackTrace? st]) {
    if (!_final.isCompleted) _final.completeError(error, st);
    unawaited(_responses.close());
  }
}

/// INVITE-specific handle. Exposes the established UAC-side [Dialog]
/// once a tag-bearing response has arrived, plus end-to-end ACK and
/// CANCEL operations.
final class UacInviteHandle extends UacRequestHandle {
  UacInviteHandle(super.ops, super.ctx);

  Dialog? _dialog;

  Dialog? get dialog => _dialog;

  /// Set by the runner when the first tag-bearing response promotes
  /// this INVITE into a (possibly early) UAC dialog.
  // ignore: use_setters_to_change_properties
  void setDialog(Dialog d) => _dialog = d;

  /// End-to-end ACK on a 2xx INVITE response (RFC 3261 §13.2.2.4):
  /// new client transaction, fresh top-Via branch, dialog routing.
  Future<void> ack({List<int> body = const [], String? contentType}) =>
      _ops.sendDialogAck(this, body: body, contentType: contentType);

  /// CANCEL the in-progress INVITE (RFC 3261 §9.1). Reuses the
  /// INVITE's top-Via branch and CSeq number; the To-tag (if any) is
  /// stripped.
  Future<void> cancel() => _ops.sendCancel(this);
}
