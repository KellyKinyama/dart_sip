import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';

import 'uas_context.dart';
import 'uas_reply.dart';
import 'uas_runner.dart';

const _parser = SipParser();

/// UAS dispatcher wired to a [TransactionManager] (RFC 3261 §17.2).
///
/// Compared to the plain [UasRunner], this variant:
///   * absorbs INVITE / non-INVITE retransmissions in the §17.2
///     server FSMs,
///   * lets the INVITE server FSM ship Timer G retransmissions of
///     non-2xx finals and arms Timer H to time out the missing ACK,
///   * dispatches non-2xx in-transaction ACKs as
///     [AckReceivedEvent]s from the INVITE server tx (the TU is
///     notified via [onAck] only for 2xx end-to-end ACKs, which
///     arrive as brand-new requests per §17.1.1.2 — there is no
///     server tx for those),
///   * holds the same handler surface ([UasInviteHandler],
///     [UasInDialogHandler], [UasAckHandler], [UasNonDialogHandler])
///     and the same [UasReply] value type as [UasRunner].
final class TransactionalUasRunner {
  TransactionalUasRunner({
    required this.transport,
    required this.dialogStore,
    required this.localContact,
    this.contactFor,
    this.contactForRequest,
    Scheduler scheduler = const SystemScheduler(),
    SipTimers timers = const SipTimers(),
    TransactionManager? transactionManager,
    this.onInvite,
    this.onAck,
    this.onInDialogRequest,
    this.onNonDialogRequest,
    this.onError,
    String Function()? localTagGenerator,
    Random? random,
  }) : _scheduler = scheduler,
       _timers = timers,
       _rng = random ?? Random.secure(),
       _localTagGenerator =
           localTagGenerator ?? _defaultTagGenerator(random ?? Random.secure()),
       manager =
           transactionManager ??
           TransactionManager(
             scheduler: scheduler,
             timers: timers,
             send: (bytes, dest) {
               transport.send(bytes, dest).catchError((
                 Object e,
                 StackTrace st,
               ) {
                 // Async transport failures are surfaced via onError if
                 // wired; otherwise swallowed (Timer G/H/J will still
                 // bound the server tx lifetime).
                 // (See TransactionalUacRunner for the same pattern.)
               });
             },
           );

  final SipTransport transport;
  final DialogStore dialogStore;
  final NameAddr localContact;

  /// Contact for responses to a request from `peer`, e.g. a host name
  /// and `transport=tls` toward TLS peers; [localContact] when `null`.
  final NameAddr Function(Endpoint peer)? contactFor;

  /// The Contact for responses to [request] from [peer], before
  /// [contactFor]: e.g. the host name the request was addressed to, for
  /// a server known by several names. `null` falls back to [contactFor].
  final NameAddr? Function(SipRequest request, Endpoint peer)?
      contactForRequest;

  NameAddr _contactFor(SipRequest request, Endpoint peer) =>
      contactForRequest?.call(request, peer) ??
      contactFor?.call(peer) ??
      localContact;
  final TransactionManager manager;

  final UasInviteHandler? onInvite;
  final UasAckHandler? onAck;
  final UasInDialogHandler? onInDialogRequest;
  final UasNonDialogHandler? onNonDialogRequest;
  final void Function(Object, StackTrace)? onError;

  final Scheduler _scheduler;
  final SipTimers _timers;
  final Random _rng;
  final String Function() _localTagGenerator;

  StreamSubscription<InboundSipMessage>? _sub;
  var _started = false;
  var _stopped = false;

  // Per-INVITE-server-tx subscription so we can clean up on
  // termination.
  final Map<TransactionKey, StreamSubscription<TransactionEvent>> _serverSubs =
      {};

  // Per-INVITE-server-tx dialog (used to route the in-transaction
  // ACK on a 2xx — there isn't one — but more importantly to invoke
  // onAck on the rare case the user wants ACK notifications for
  // non-2xx finals too).
  final Map<TransactionKey, Dialog> _txDialogs = {};

  // RFC 3262 reliable-provisional state, keyed by the early
  // dialog's id. Created lazily the first time the user calls
  // sendReliableProvisional, cleared after the INVITE handler
  // returns (success or failure).
  final Map<DialogId, _EarlyReliable> _reliableByDialog = {};

  Future<void> start() async {
    if (_started) throw StateError('TransactionalUasRunner already started');
    if (_stopped) throw StateError('TransactionalUasRunner already stopped');
    _started = true;
    _sub = transport.incoming.listen(_dispatch);
  }

  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await _sub?.cancel();
    _sub = null;
    for (final s in _serverSubs.values) {
      await s.cancel();
    }
    _serverSubs.clear();
    await manager.shutdown();
  }

  @visibleForTesting
  int get activeServerTxCount => _serverSubs.length;

  // ---------------- transport ingress ----------------

  void _dispatch(InboundSipMessage inbound) {
    try {
      final absorbed = manager.handle(inbound);
      if (absorbed) return;
      // Brand-new request (or response with no matching client tx).
      // Responses ignored — this is a UAS.
      if (inbound.message is SipRequest) {
        unawaited(_onNewServerRequest(inbound));
      }
    } catch (e, st) {
      onError?.call(e, st);
    }
  }

  // The manager was constructed without an onNewServerRequest hook
  // (we cannot reference `this` in an initializer list). Instead we
  // dispatch fresh requests ourselves from [_dispatch] above.

  // ---------------- new-request dispatch ----------------

  Future<void> _onNewServerRequest(InboundSipMessage inbound) async {
    final msg = inbound.message;
    if (msg is! SipRequest) return;
    try {
      await _dispatchRequest(inbound, msg);
    } catch (e, st) {
      onError?.call(e, st);
    }
  }

  Future<void> _dispatchRequest(
    InboundSipMessage inbound,
    SipRequest req,
  ) async {
    final to = req.parseTo();
    final from = req.parseFrom();
    final callId = req.callId;
    if (callId == null) {
      await _send400(inbound);
      return;
    }

    // CANCEL is matched to its INVITE by transaction, never by dialog
    // (RFC 3261 §9.2), even when a client wrongly copies a provisional's
    // To-tag into it.
    final toTag = to.tag;
    final fromTag = from.tag;
    if (req.method != 'CANCEL' &&
        toTag != null &&
        toTag.isNotEmpty &&
        fromTag != null) {
      final id = DialogId(callId: callId, localTag: toTag, remoteTag: fromTag);
      // PRACK on an early dialog (RFC 3262): the dialog is not yet
      // in dialogStore but is tracked in _reliableByDialog. Look
      // there before falling back to the persistent store.
      final dialog = dialogStore.get(id) ?? _reliableByDialog[id]?.dialog;
      if (dialog == null) {
        if (req.method == 'ACK') return;
        await _replyOutOfDialog(
          inbound,
          UasReply.status(481, 'Call/Transaction Does Not Exist'),
        );
        return;
      }
      await _dispatchInDialog(inbound, req, dialog);
      return;
    }

    switch (req.method) {
      case 'INVITE':
        await _dispatchInvite(inbound, req);
      case 'ACK':
        // Stray ACK (no To-tag we know) — drop silently.
        return;
      default:
        final handler = onNonDialogRequest;
        if (handler == null) {
          await _replyOutOfDialog(
            inbound,
            UasReply.status(405, 'Method Not Allowed'),
          );
          return;
        }
        // As in-dialog: retransmissions while the handler works are
        // absorbed by the server tx.
        _ensureServerTx(inbound, req);
        final reply = await handler(inbound);
        if (reply is UasNoReply) _dropServerTx(req);
        await _replyOutOfDialog(inbound, reply);
    }
  }

  Future<void> _dispatchInDialog(
    InboundSipMessage inbound,
    SipRequest req,
    Dialog dialog,
  ) async {
    final method = req.method;

    if (method == 'ACK') {
      // End-to-end ACK to a 2xx (no server tx exists for it).
      if (dialog.state == DialogState.early) dialog.confirm();
      await onAck?.call(dialog, inbound);
      return;
    }

    if (method == 'PRACK') {
      await _handlePrack(inbound, req, dialog);
      return;
    }

    // The server tx exists before the handler runs (a B2BUA's may wait
    // for the other leg longer than T1), so retransmissions that arrive
    // meanwhile are absorbed (RFC 3261 §17.2.2) instead of looking like
    // new requests with a stale CSeq.
    _ensureServerTx(inbound, req);

    final cseq = req.parseCSeq().sequence;
    try {
      dialog.noteIncomingCSeq(cseq);
    } on StateError {
      await _replyViaServerTx(
        inbound,
        UasReply.status(500, 'Server Internal Error'),
        dialog: dialog,
      );
      return;
    }

    if (method == 'INVITE' || method == 'UPDATE') {
      final contacts = req.parseContacts();
      if (contacts.isNotEmpty) dialog.updateRemoteTarget(contacts.first);
    }

    final handler = onInDialogRequest;
    final reply = handler == null
        ? UasReply.status(405, 'Method Not Allowed')
        : await handler(dialog, inbound);
    if (reply is UasNoReply) _dropServerTx(req);
    await _replyViaServerTx(inbound, reply, dialog: dialog);

    if (method == 'BYE' && reply is UasStatusReply && reply.isSuccess) {
      dialog.terminate();
      dialogStore.remove(dialog.id);
    }
  }

  Future<void> _dispatchInvite(
    InboundSipMessage inbound,
    SipRequest req,
  ) async {
    final handler = onInvite;
    if (handler == null) {
      await _replyViaServerTx(inbound, UasReply.status(501, 'Not Implemented'));
      return;
    }

    final localTag = _localTagGenerator();
    final Dialog dialog;
    try {
      dialog = Dialog.uasFromRequest(
        req,
        localTag: localTag,
        secure: inbound.source.protocol.secure,
      );
    } on ArgumentError {
      await _replyViaServerTx(inbound, UasReply.status(400, 'Bad Request'));
      return;
    }

    // Create the server tx now so the early dialog's provisional
    // responses can route through it.
    final tx = _ensureServerTx(inbound, req);
    if (tx is InviteServerTransaction) {
      _txDialogs[tx.key] = dialog;
    }

    final ctx = UasInviteContext.internal(
      dialog: dialog,
      sendProvisional: (reply) =>
          _replyViaServerTx(inbound, reply, dialog: dialog),
      sendReliable: (reply) =>
          _sendReliableProvisional(inbound, req, dialog, reply),
    );
    try {
      final reply = await handler(inbound, ctx);
      if (reply is UasStatusReply && reply.isProvisional) {
        throw StateError(
          'INVITE handler must return a final response, not a provisional',
        );
      }
      await _replyViaServerTx(inbound, reply, dialog: dialog);

      if (reply is UasStatusReply && reply.isSuccess) {
        dialog.confirm();
        dialogStore.put(dialog);
      }
    } finally {
      _cancelReliableState(dialog.id);
    }
  }

  // ---------------- response routing ----------------

  Future<void> _replyOutOfDialog(InboundSipMessage inbound, UasReply reply) =>
      _replyViaServerTx(inbound, reply);

  Future<void> _replyViaServerTx(
    InboundSipMessage inbound,
    UasReply reply, {
    Dialog? dialog,
  }) async {
    if (reply is UasNoReply) return;
    if (reply is! UasStatusReply) return;
    final req = inbound.message as SipRequest;
    final bytes = UasRunner.buildResponse(
      request: req,
      reply: reply,
      localTag: _tagFor(reply, dialog),
      defaultContact: _contactFor(req, inbound.source),
    );
    final tx = _ensureServerTx(inbound, req);
    if (tx == null) {
      // Method that has no server tx (ACK) — fall back to transport.
      await transport.send(bytes, inbound.source);
      return;
    }
    final parsed = _parser.parse(bytes) as SipResponse;
    tx.sendResponse(parsed, bytes);
  }

  ServerTransaction? _ensureServerTx(
    InboundSipMessage inbound,
    SipRequest req,
  ) {
    if (req.method == 'ACK') return null;
    final key = TransactionKey.forRequest(req);
    if (key == null) return null;
    final existing = manager[key];
    if (existing is ServerTransaction) return existing;
    final tx = manager.createServerTransaction(req, inbound.source);
    _wireServerTx(tx);
    return tx;
  }

  /// Ends the server tx [req] got before its handler answered
  /// [UasReply.none]: nothing will be sent on it.
  void _dropServerTx(SipRequest req) {
    final key = TransactionKey.forRequest(req);
    final tx = key == null ? null : manager[key];
    if (tx is ServerTransaction) tx.terminate();
  }

  void _wireServerTx(ServerTransaction tx) {
    _serverSubs[tx.key] = tx.events.listen((evt) {
      try {
        switch (evt) {
          case AckReceivedEvent():
            // In-transaction ACK on a non-2xx final — the FSM has
            // moved to Confirmed and will arm Timer I; the dialog
            // (if we built one) was never stored. Nothing to do.
            break;
          case TransactionTerminatedEvent():
            _serverSubs.remove(tx.key)?.cancel();
            _txDialogs.remove(tx.key);
          case TransactionTimeoutEvent():
            // Timer H fired without ACK (INVITE server tx) — drop the
            // half-built dialog if we created one.
            final dialog = _txDialogs.remove(tx.key);
            if (dialog != null) {
              dialog.terminate();
              dialogStore.remove(dialog.id);
            }
          case TransportFailureEvent(:final error):
            onError?.call(error, StackTrace.current);
          case ProvisionalResponseEvent():
          case FinalResponseEvent():
          case RequestRetransmissionEvent():
            // Client-side events / informational only.
            break;
        }
      } catch (e, st) {
        onError?.call(e, st);
      }
    });
  }

  Future<void> _send400(InboundSipMessage inbound) =>
      _replyOutOfDialog(inbound, UasReply.status(400, 'Bad Request'));

  String? _tagFor(UasStatusReply reply, Dialog? dialog) {
    if (reply.code == 100) return null;
    return dialog?.localTag;
  }

  // ---------------- RFC 3262 reliable provisionals ----------------

  Future<void> _sendReliableProvisional(
    InboundSipMessage inbound,
    SipRequest invite,
    Dialog dialog,
    UasReply reply,
  ) async {
    if (reply is! UasStatusReply || !reply.isProvisional) {
      throw ArgumentError.value(
        reply,
        'reply',
        'sendReliableProvisional accepts only 1xx UasStatusReply',
      );
    }
    final inviteCseq = invite.parseCSeq().sequence;
    final state = _reliableByDialog.putIfAbsent(
      dialog.id,
      () => _EarlyReliable(
        dialog: dialog,
        inviteCseq: inviteCseq,
        // RFC 3262 §3: initial RSeq is a 31-bit positive integer.
        nextRseq: 1 + _rng.nextInt(0x7fffffff - 1),
      ),
    );
    final rseq = state.nextRseq++;

    final stamped = _stampReliableHeaders(reply, rseq);
    final bytes = UasRunner.buildResponse(
      request: invite,
      reply: stamped,
      localTag: dialog.localTag,
      defaultContact: _contactFor(invite, inbound.source),
    );

    // Drive the INVITE server FSM with the initial provisional so
    // it advances out of Trying into Proceeding. Subsequent
    // retransmissions bypass the FSM and go straight to transport
    // (the FSM does not natively retransmit provisionals).
    final tx = _ensureServerTx(inbound, invite);
    if (tx != null) {
      final parsed = _parser.parse(bytes) as SipResponse;
      tx.sendResponse(parsed, bytes);
    } else {
      await transport.send(bytes, inbound.source);
    }

    final pending = _ReliablePending(bytes: bytes, dest: inbound.source);
    state.pending[rseq] = pending;
    _armRetransmit(state, rseq, pending, _timers.t1);
    pending.timeoutTask = _scheduler.schedule(_timers.sixtyFourT1, () {
      if (state.pending[rseq] != pending) return;
      pending.task?.cancel();
      state.pending.remove(rseq);
      if (!pending.acked.isCompleted) {
        pending.acked.completeError(
          TimeoutException(
            'no PRACK for RSeq=$rseq within 64*T1',
            _timers.sixtyFourT1,
          ),
        );
      }
    });

    try {
      await pending.acked.future;
    } finally {
      pending.task?.cancel();
      pending.timeoutTask?.cancel();
      state.pending.remove(rseq);
    }
  }

  UasStatusReply _stampReliableHeaders(UasStatusReply reply, int rseq) {
    final extra = <MapEntry<String, String>>[
      ...reply.extraHeaders.where(
        (h) =>
            h.key.toLowerCase() != 'require' && h.key.toLowerCase() != 'rseq',
      ),
      const MapEntry('Require', '100rel'),
      MapEntry('RSeq', '$rseq'),
    ];
    return UasStatusReply(
      reply.code,
      reply.reason,
      body: reply.body,
      contentType: reply.contentType,
      contact: reply.contact,
      extraHeaders: extra,
    );
  }

  void _armRetransmit(
    _EarlyReliable state,
    int rseq,
    _ReliablePending pending,
    Duration delay,
  ) {
    pending.task = _scheduler.schedule(delay, () {
      // Already PRACKed, timed out, or torn down.
      if (state.pending[rseq] != pending) return;
      transport.send(pending.bytes, pending.dest).catchError((
        Object e,
        StackTrace st,
      ) {
        onError?.call(e, st);
      });
      var next = delay * 2;
      if (next > _timers.t2) next = _timers.t2;
      _armRetransmit(state, rseq, pending, next);
    });
  }

  Future<void> _handlePrack(
    InboundSipMessage inbound,
    SipRequest req,
    Dialog dialog,
  ) async {
    final rackRaw = req.firstHeader('rack')?.value().trim();
    final parts = rackRaw?.split(RegExp(r'\s+'));
    if (parts == null || parts.length < 3) {
      await _replyViaServerTx(
        inbound,
        UasReply.status(400, 'Bad Request'),
        dialog: dialog,
      );
      return;
    }
    final rseq = int.tryParse(parts[0]);
    final state = _reliableByDialog[dialog.id];
    final pending = (rseq == null) ? null : state?.pending[rseq];
    if (pending == null) {
      await _replyViaServerTx(
        inbound,
        UasReply.status(481, 'Call/Transaction Does Not Exist'),
        dialog: dialog,
      );
      return;
    }
    pending.task?.cancel();
    pending.timeoutTask?.cancel();
    if (!pending.acked.isCompleted) pending.acked.complete();
    state!.pending.remove(rseq);
    await _replyViaServerTx(
      inbound,
      UasReply.status(200, 'OK'),
      dialog: dialog,
    );
  }

  void _cancelReliableState(DialogId id) {
    final state = _reliableByDialog.remove(id);
    if (state == null) return;
    for (final p in state.pending.values) {
      p.task?.cancel();
      p.timeoutTask?.cancel();
      if (!p.acked.isCompleted) {
        p.acked.completeError(
          StateError('INVITE transaction ended before PRACK arrived'),
        );
      }
    }
    state.pending.clear();
  }
}

final class _EarlyReliable {
  _EarlyReliable({
    required this.dialog,
    required this.inviteCseq,
    required this.nextRseq,
  });

  final Dialog dialog;
  final int inviteCseq;
  int nextRseq;
  final Map<int, _ReliablePending> pending = {};
}

final class _ReliablePending {
  _ReliablePending({required this.bytes, required this.dest});

  final Uint8List bytes;
  final Endpoint dest;
  final Completer<void> acked = Completer<void>();
  ScheduledTask? task;
  ScheduledTask? timeoutTask;
}

String Function() _defaultTagGenerator(Random rng) {
  return () {
    final bytes = Uint8List(9);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = rng.nextInt(256);
    }
    // base64Url tag, padding stripped.
    return _b64UrlNoPad(bytes);
  };
}

String _b64UrlNoPad(Uint8List bytes) {
  // Inlined to avoid pulling dart:convert just for this.
  const alpha =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  final sb = StringBuffer();
  var i = 0;
  while (i + 3 <= bytes.length) {
    final n = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2];
    sb
      ..writeCharCode(alpha.codeUnitAt((n >> 18) & 0x3f))
      ..writeCharCode(alpha.codeUnitAt((n >> 12) & 0x3f))
      ..writeCharCode(alpha.codeUnitAt((n >> 6) & 0x3f))
      ..writeCharCode(alpha.codeUnitAt(n & 0x3f));
    i += 3;
  }
  if (i == bytes.length - 1) {
    final n = bytes[i] << 16;
    sb
      ..writeCharCode(alpha.codeUnitAt((n >> 18) & 0x3f))
      ..writeCharCode(alpha.codeUnitAt((n >> 12) & 0x3f));
  } else if (i == bytes.length - 2) {
    final n = (bytes[i] << 16) | (bytes[i + 1] << 8);
    sb
      ..writeCharCode(alpha.codeUnitAt((n >> 18) & 0x3f))
      ..writeCharCode(alpha.codeUnitAt((n >> 12) & 0x3f))
      ..writeCharCode(alpha.codeUnitAt((n >> 6) & 0x3f));
  }
  return sb.toString();
}
