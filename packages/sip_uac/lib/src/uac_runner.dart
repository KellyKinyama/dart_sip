import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transport/sip_transport.dart';

import 'handle.dart';
import 'outbound_request.dart';
import 'request_ctx.dart';

const String _magicCookie = 'z9hG4bK';

/// Top-level UAC initiator (RFC 3261 §8.1 / §13 / §9).
///
/// Subscribes to a [SipTransport], builds out-of-dialog requests
/// ([send] / [invite]), correlates incoming responses to their client
/// transaction by top-Via branch + CSeq method (§17.1.3), and
/// surfaces each transaction as a [UacRequestHandle].
///
/// This implementation does **not** layer in `sip_transaction`:
/// there are no retransmissions, no Timer A/B/F, and no transport-
/// level retry. Use `TransactionalUacRunner` (in the same package)
/// for that.
///
/// INVITE-specific responsibilities:
///   * Build a UAC-side [Dialog] from the first tag-bearing response
///     (early on 1xx-with-tag, confirmed on 2xx) per §12.1.2.
///   * Auto-emit the in-transaction ACK on non-2xx finals (§17.1.1.3)
///     reusing the INVITE's top-Via branch and CSeq number.
///   * Expose [UacInviteHandle.ack] for the end-to-end 2xx ACK
///     (§13.2.2.4) which routes via the dialog and uses a fresh
///     branch.
///   * Expose [UacInviteHandle.cancel] (§9.1).
final class UacRunner implements UacRunnerOps {
  UacRunner({
    required this.transport,
    required this.localContact,
    DialogStore? dialogStore,
    Endpoint? viaSentBy,
    String Function()? branchFactory,
    String Function()? tagFactory,
    String Function()? callIdFactory,
    void Function(Object error, StackTrace st)? onError,
    Random? random,
  })  : dialogStore = dialogStore ?? InMemoryDialogStore(),
        _viaSentBy = viaSentBy,
        _branchFactory =
            branchFactory ?? _defaultBranchFactory(random ?? Random.secure()),
        _tagFactory =
            tagFactory ?? _defaultTokenFactory(random ?? Random.secure(), 9),
        _callIdFactory =
            callIdFactory ?? _defaultCallIdFactory(random ?? Random.secure()),
        _onError = onError;

  final SipTransport transport;

  /// Default Contact stamped onto INVITE when [OutboundRequest.contact]
  /// is null. Re-INVITE / target refresh is the dialog's concern.
  final NameAddr localContact;

  final DialogStore dialogStore;
  final Endpoint? _viaSentBy;
  final String Function() _branchFactory;
  final String Function() _tagFactory;
  final String Function() _callIdFactory;
  final void Function(Object, StackTrace)? _onError;

  final Map<String, UacRequestHandle> _pending = {};
  StreamSubscription<InboundSipMessage>? _sub;

  /// Subscribe to the transport. Throws [StateError] on double-start.
  void start() {
    if (_sub != null) {
      throw StateError('UacRunner already started');
    }
    _sub = transport.incoming.listen(_dispatch);
  }

  /// Detach from the transport. Any outstanding handles stay open;
  /// the caller should drain or cancel them.
  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
  }

  /// Visible for tests / inspection: active client-transaction count.
  @visibleForTesting
  int get pendingCount => _pending.length;

  /// Send a non-INVITE out-of-dialog request.
  Future<UacRequestHandle> send(
    OutboundRequest req,
    Endpoint destination,
  ) async {
    if (req.method.toUpperCase() == 'INVITE') {
      return invite(req, destination);
    }
    final ctx = _build(req, destination);
    final handle = UacRequestHandle(this, ctx);
    _pending[_key(ctx.branch, ctx.method)] = handle;
    await transport.send(ctx.bytes, destination);
    return handle;
  }

  /// Send an INVITE.
  Future<UacInviteHandle> invite(
    OutboundRequest req,
    Endpoint destination,
  ) async {
    if (req.method.toUpperCase() != 'INVITE') {
      throw ArgumentError.value(req.method, 'req.method', 'must be INVITE');
    }
    final withContact = req.contact == null
        ? OutboundRequest(
            method: 'INVITE',
            requestUri: req.requestUri,
            from: req.from,
            to: req.to,
            callId: req.callId,
            cseq: req.cseq,
            contact: localContact,
            body: req.body,
            contentType: req.contentType,
            maxForwards: req.maxForwards,
            extraHeaders: req.extraHeaders,
          )
        : req;
    final ctx = _build(withContact, destination);
    final handle = UacInviteHandle(this, ctx);
    _pending[_key(ctx.branch, 'INVITE')] = handle;
    await transport.send(ctx.bytes, destination);
    return handle;
  }

  UacRequestCtx _build(OutboundRequest req, Endpoint destination) =>
      buildUacRequestBytes(
        request: req,
        destination: destination,
        viaSentBy: _viaSentBy ?? transport.localEndpoint,
        branchFactory: _branchFactory,
        tagFactory: _tagFactory,
        callIdFactory: _callIdFactory,
      );

  void _dispatch(InboundSipMessage inbound) {
    final msg = inbound.message;
    if (msg is! SipResponse) return;
    try {
      _dispatchResponse(inbound, msg);
    } catch (e, st) {
      _onError?.call(e, st);
    }
  }

  void _dispatchResponse(InboundSipMessage inbound, SipResponse rsp) {
    final vias = rsp.parseVias();
    if (vias.isEmpty) return;
    final branch = vias.first.branch;
    if (branch == null) return;
    final CSeqHeader cseq;
    try {
      cseq = rsp.parseCSeq();
    } on SipParseError {
      return;
    }
    final key = _key(branch, cseq.method);
    final handle = _pending[key];
    if (handle == null) return;

    if (handle.ctx.method == 'INVITE' && rsp.statusCode >= 300) {
      unawaited(transport.send(
        buildNon2xxAckBytes(invite: handle.ctx, response: rsp),
        handle.ctx.destination,
      ));
    }

    if (handle is UacInviteHandle) {
      _maybePromoteDialog(handle, inbound, rsp);
    }

    handle.emit(rsp);

    if (rsp.statusCode >= 200) {
      _pending.remove(key);
      handle.complete(rsp);
    }
  }

  void _maybePromoteDialog(
    UacInviteHandle handle,
    InboundSipMessage inbound,
    SipResponse rsp,
  ) {
    final toTag = rsp.parseTo().tag;
    if (toTag == null || toTag.isEmpty || rsp.statusCode < 101) return;
    final secure = inbound.source.protocol == TransportProtocol.tls ||
        inbound.source.protocol == TransportProtocol.wss;
    if (handle.dialog == null) {
      try {
        handle.setDialog(
          Dialog.uacFromResponse(handle.ctx.parsed, rsp, secure: secure),
        );
      } on ArgumentError {
        // Response lacked Contact etc. — leave dialog null.
      }
    }
    final dialog = handle.dialog;
    if (dialog != null &&
        rsp.statusCode >= 200 &&
        rsp.statusCode < 300 &&
        dialog.state == DialogState.early) {
      dialog.confirm();
      dialogStore.put(dialog);
    }
  }

  @override
  Future<void> sendCancel(UacInviteHandle handle) async {
    final bytes = buildCancelBytes(invite: handle.ctx);
    await transport.send(bytes, handle.ctx.destination);
  }

  @override
  Future<void> sendDialogAck(
    UacInviteHandle handle, {
    List<int> body = const [],
    String? contentType,
  }) async {
    final dialog = handle.dialog;
    if (dialog == null) {
      throw StateError(
        'cannot ACK before a dialog-establishing response arrived',
      );
    }
    final branch = '$_magicCookie${_branchFactory()}';
    final sentBy = _viaSentBy ?? transport.localEndpoint;
    final via = ViaHeader(
      protocolName: 'SIP',
      protocolVersion: '2.0',
      transport: sentBy.protocol.token,
      host: sentBy.address.address,
      port: sentBy.port,
      params: SipParams.fromEntries(<MapEntry<String, String?>>[
        MapEntry('branch', branch),
      ]),
    );
    final bytes = dialog.buildRequest(
      method: 'ACK',
      via: via,
      cseqOverride: handle.ctx.cseq,
      body: body,
      contentType: contentType,
    );
    await transport.send(bytes, handle.ctx.destination);
  }

  static String _key(String branch, String method) => '$branch|$method';
}

String Function() _defaultBranchFactory(Random rng) =>
    _defaultTokenFactory(rng, 7);

String Function() _defaultTokenFactory(Random rng, int n) {
  return () {
    final bytes = Uint8List(n);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = rng.nextInt(256);
    }
    return base64Url.encode(bytes).replaceAll('=', '');
  };
}

String Function() _defaultCallIdFactory(Random rng) {
  final tok = _defaultTokenFactory(rng, 12);
  return () => '${tok()}@dart-sip';
}

@visibleForTesting
String Function() defaultBranchFactoryForTests(Random rng) =>
    _defaultBranchFactory(rng);
