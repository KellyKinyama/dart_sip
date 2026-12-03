import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';

import 'handle.dart';
import 'outbound_request.dart';
import 'request_ctx.dart';

const String _magicCookie = 'z9hG4bK';

/// Thrown via [UacRequestHandle.finalResponse] when the underlying
/// client transaction times out (Timer B for INVITE, Timer F for
/// non-INVITE — RFC 3261 §17.1).
class UacTransactionTimeoutException implements Exception {
  const UacTransactionTimeoutException({
    required this.method,
    required this.branch,
  });

  final String method;
  final String branch;

  @override
  String toString() =>
      'UacTransactionTimeoutException(method: $method, branch: $branch)';
}

/// Thrown via [UacRequestHandle.finalResponse] when the underlying
/// transport reported a send failure that the transaction layer
/// surfaced as [TransportFailureEvent].
class UacTransportFailureException implements Exception {
  const UacTransportFailureException(this.cause);

  final Object cause;

  @override
  String toString() => 'UacTransportFailureException($cause)';
}

/// UAC initiator wired to a [TransactionManager] (RFC 3261 §17.1).
///
/// Compared to the plain [UacRunner], this variant:
///   * runs INVITE / non-INVITE client FSMs for every request
///     (Timers A / E retransmissions, Timer B / F timeouts),
///   * lets the INVITE client FSM emit the in-transaction ACK on
///     non-2xx finals (§17.1.1.3) — no bookkeeping required from us,
///   * sends CANCEL via its own non-INVITE client transaction
///     (§9.1) so its retransmissions / Timer F are tracked too,
///   * still ships the 2xx ACK directly via the transport (§13.2.2.4
///     — that ACK is transaction-less from the UAC's perspective),
///   * surfaces transaction timeouts as
///     [UacTransactionTimeoutException] and transport failures as
///     [UacTransportFailureException] through
///     [UacRequestHandle.finalResponse].
final class TransactionalUacRunner implements UacRunnerOps {
  TransactionalUacRunner({
    required this.transport,
    required this.localContact,
    this.contactFor,
    Scheduler scheduler = const SystemScheduler(),
    SipTimers timers = const SipTimers(),
    TransactionManager? transactionManager,
    DialogStore? dialogStore,
    Endpoint? viaSentBy,
    String Function()? branchFactory,
    String Function()? tagFactory,
    String Function()? callIdFactory,
    void Function(Object error, StackTrace st)? onError,
    Random? random,
    this.autoPrack = false,
  })  : dialogStore = dialogStore ?? InMemoryDialogStore(),
        _viaSentBy = viaSentBy,
        _branchFactory =
            branchFactory ?? _defaultBranchFactory(random ?? Random.secure()),
        _tagFactory =
            tagFactory ?? _defaultTokenFactory(random ?? Random.secure(), 9),
        _callIdFactory =
            callIdFactory ?? _defaultCallIdFactory(random ?? Random.secure()),
        _onError = onError,
        manager = transactionManager ??
            TransactionManager(
              scheduler: scheduler,
              timers: timers,
              send: (bytes, dest) {
                // The transaction layer's TransactionSend is sync void;
                // we forward to the async transport and swallow async
                // errors (Timer A/E retransmissions and Timer B/F
                // timeouts cover the visibility gap). Callers wanting
                // per-send error visibility should pass [onError].
                transport.send(bytes, dest).catchError((Object e, StackTrace st) {
                  onError?.call(e, st);
                });
              },
            );

  final SipTransport transport;
  final NameAddr localContact;

  /// Contact for INVITEs (and PRACKs) sent to `destination`, e.g. a host
  /// name and `transport=tls` toward TLS peers; [localContact] when
  /// `null` or when the request names its own.
  final NameAddr Function(Endpoint destination)? contactFor;
  final TransactionManager manager;
  final DialogStore dialogStore;
  final Endpoint? _viaSentBy;
  final String Function() _branchFactory;
  final String Function() _tagFactory;
  final String Function() _callIdFactory;
  final void Function(Object, StackTrace)? _onError;

  /// When `true`, automatically emit a PRACK (RFC 3262) on every
  /// reliable provisional response (1xx carrying `Require: 100rel`
  /// and an `RSeq`) once an early dialog has been established by
  /// the to-tag. PRACK retransmissions of the same `RSeq` (caused
  /// by the UAS retransmitting the reliable provisional until
  /// acknowledged) are deduped per dialog. The caller is
  /// responsible for advertising `Supported: 100rel` in the
  /// originating INVITE via `OutboundRequest.extraHeaders` when
  /// negotiation is required.
  final bool autoPrack;

  final Map<DialogId, Set<int>> _prackedRSeqsByDialog =
      <DialogId, Set<int>>{};

  final Map<TransactionKey, UacRequestHandle> _byKey = {};
  StreamSubscription<InboundSipMessage>? _sub;

  void start() {
    if (_sub != null) {
      throw StateError('TransactionalUacRunner already started');
    }
    _sub = transport.incoming.listen(_dispatch);
  }

  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
  }

  @visibleForTesting
  int get pendingCount => _byKey.length;

  /// Send a non-INVITE out-of-dialog request via a managed non-INVITE
  /// client transaction.
  Future<UacRequestHandle> send(
    OutboundRequest req,
    Endpoint destination,
  ) async {
    if (req.method.toUpperCase() == 'INVITE') {
      return invite(req, destination);
    }
    final ctx = _build(req, destination);
    final handle = UacRequestHandle(this, ctx);
    final tx = manager.createNonInviteClient(
      request: ctx.parsed,
      requestBytes: ctx.bytes,
      destination: destination,
    );
    _byKey[tx.key] = handle;
    _wireClient(tx, handle, isInvite: false);
    tx.start();
    return handle;
  }

  /// Send an INVITE via a managed INVITE client transaction.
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
            contact: contactFor?.call(destination) ?? localContact,
            body: req.body,
            contentType: req.contentType,
            maxForwards: req.maxForwards,
            extraHeaders: req.extraHeaders,
          )
        : req;
    final ctx = _build(withContact, destination);
    final handle = UacInviteHandle(this, ctx);
    final tx = manager.createInviteClient(
      request: ctx.parsed,
      requestBytes: ctx.bytes,
      destination: destination,
    );
    _byKey[tx.key] = handle;
    _wireClient(tx, handle, isInvite: true);
    tx.start();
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
    try {
      manager.handle(inbound);
    } catch (e, st) {
      _onError?.call(e, st);
    }
  }

  void _wireClient(
    ClientTransaction tx,
    UacRequestHandle handle, {
    required bool isInvite,
  }) {
    tx.events.listen((evt) {
      try {
        switch (evt) {
          case ProvisionalResponseEvent(:final response):
            if (isInvite) {
              _maybePromoteDialog(handle as UacInviteHandle, response);
              _maybeSendPrack(handle, response);
            }
            handle.emit(response);
          case FinalResponseEvent(:final response):
            if (isInvite) {
              _maybePromoteDialog(handle as UacInviteHandle, response);
            }
            handle.emit(response);
            handle.complete(response);
          case TransactionTimeoutEvent():
            handle.fail(UacTransactionTimeoutException(
              method: handle.ctx.method,
              branch: handle.ctx.branch,
            ));
          case TransportFailureEvent(:final error):
            handle.fail(UacTransportFailureException(error));
          case TransactionTerminatedEvent():
            _byKey.remove(tx.key);
          case AckReceivedEvent():
          case RequestRetransmissionEvent():
            // Server-side events — should not reach a client tx.
            break;
        }
      } catch (e, st) {
        _onError?.call(e, st);
      }
    });
  }

  void _maybePromoteDialog(UacInviteHandle handle, SipResponse rsp) {
    final toTag = rsp.parseTo().tag;
    if (toTag == null || toTag.isEmpty || rsp.statusCode < 101) return;
    final secure =
        handle.ctx.destination.protocol == TransportProtocol.tls ||
            handle.ctx.destination.protocol == TransportProtocol.wss;
    if (handle.dialog == null) {
      try {
        handle.setDialog(
          Dialog.uacFromResponse(handle.ctx.parsed, rsp, secure: secure),
        );
      } on ArgumentError {
        // Response lacked Contact — leave dialog null.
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

  // RFC 3262: when a UAS sends a reliable 1xx (`Require: 100rel`
  // and a strictly-increasing `RSeq`), the UAC ACKs it with a
  // PRACK request that echoes the RSeq + INVITE CSeq in `RAck`.
  // The UAS retransmits the reliable 1xx until PRACK arrives, so
  // we dedupe per dialog by RSeq to send PRACK only once.
  void _maybeSendPrack(UacInviteHandle handle, SipResponse rsp) {
    if (!autoPrack) return;
    final dialog = handle.dialog;
    if (dialog == null) return;
    final require = rsp.firstHeader('require')?.value();
    if (require == null || !_hasToken(require, '100rel')) return;
    final rseqRaw = rsp.firstHeader('rseq')?.value().trim();
    final rseq = rseqRaw == null ? null : int.tryParse(rseqRaw);
    if (rseq == null) return;
    final acked =
        _prackedRSeqsByDialog.putIfAbsent(dialog.id, () => <int>{});
    if (!acked.add(rseq)) return;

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
      method: 'PRACK',
      via: via,
      contact: contactFor?.call(handle.ctx.destination) ?? localContact,
      extraHeaders: <MapEntry<String, String>>[
        MapEntry('RAck', '$rseq ${handle.ctx.cseq} INVITE'),
      ],
    );
    final parsed = const SipParser().parse(bytes) as SipRequest;
    final tx = manager.createNonInviteClient(
      request: parsed,
      requestBytes: Uint8List.fromList(bytes),
      destination: handle.ctx.destination,
    );
    tx.events.listen((evt) {
      if (evt is TransportFailureEvent) {
        _onError?.call(evt.error, StackTrace.current);
      }
    });
    tx.start();
  }

  static bool _hasToken(String headerValue, String token) {
    final lowerToken = token.toLowerCase();
    for (final t in headerValue.split(',')) {
      if (t.trim().toLowerCase() == lowerToken) return true;
    }
    return false;
  }

  @override
  Future<void> sendCancel(UacInviteHandle handle) async {
    // RFC 3261 §9.1: CANCEL runs as its own non-INVITE client
    // transaction; reuses the INVITE's top-Via branch and CSeq
    // number, drops the To-tag.
    final bytes = buildCancelBytes(invite: handle.ctx);
    final parsed = const SipParser().parse(bytes) as SipRequest;
    final cancelTx = manager.createNonInviteClient(
      request: parsed,
      requestBytes: bytes,
      destination: handle.ctx.destination,
    );
    cancelTx.start();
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
