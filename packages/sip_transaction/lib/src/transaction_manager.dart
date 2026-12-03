import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'invite_client_transaction.dart';
import 'invite_server_transaction.dart';
import 'non_invite_client_transaction.dart';
import 'non_invite_server_transaction.dart';
import 'scheduler.dart';
import 'timers.dart';
import 'transaction.dart';
import 'transaction_key.dart';

/// Hook fired when an inbound request does not match any existing
/// server transaction. The TU uses this to create a server tx via
/// [TransactionManager.createInviteServer] / [createNonInviteServer]
/// and then to actually formulate responses.
typedef NewServerTransactionHook = void Function(InboundSipMessage inbound);

/// Owns the live transaction table and routes inbound traffic to it.
///
/// This is deliberately decoupled from `SipTransport` so it can be
/// unit-tested with a fake `send` callback and `FakeScheduler` —
/// see `test/transaction_manager_test.dart`.
final class TransactionManager {
  TransactionManager({
    required this.scheduler,
    required this.send,
    this.timers = const SipTimers(),
    NewServerTransactionHook? onNewServerRequest,
  }) : _onNewServerRequest = onNewServerRequest;

  final Scheduler scheduler;
  final TransactionSend send;
  final SipTimers timers;
  final NewServerTransactionHook? _onNewServerRequest;

  final Map<TransactionKey, Transaction> _txs = <TransactionKey, Transaction>{};

  /// [timers] for a transaction with [peer]: TCP, TLS, WS and WSS are
  /// reliable, so retransmission timers (A, E, G) are off and D, I, J, K
  /// are zero (RFC 3261 §17), whatever [timers] says. One manager can
  /// then serve a multi-transport stack.
  SipTimers timersFor(Endpoint peer) =>
      timers.reliableTransport || peer.protocol == TransportProtocol.udp
      ? timers
      : SipTimers(
          t1: timers.t1,
          t2: timers.t2,
          t4: timers.t4,
          reliableTransport: true,
        );

  /// Live snapshot of currently-tracked transactions.
  Iterable<Transaction> get transactions => _txs.values;

  int get activeCount => _txs.length;

  /// Look up a transaction by key.
  Transaction? operator [](TransactionKey key) => _txs[key];

  // ---------------- client side ----------------

  /// Create + start an INVITE client transaction. The TU must have
  /// pre-rendered [requestBytes] (so the wire is byte-identical to
  /// retransmissions).
  InviteClientTransaction startInviteClient({
    required SipRequest request,
    required Uint8List requestBytes,
    required Endpoint destination,
  }) {
    final tx = createInviteClient(
      request: request,
      requestBytes: requestBytes,
      destination: destination,
    );
    tx.start();
    return tx;
  }

  /// Construct + register an INVITE client transaction WITHOUT starting
  /// it. Use this when the caller needs to subscribe to events before
  /// the first send is attempted (e.g. to catch a synchronous
  /// [TransportFailureEvent]).
  InviteClientTransaction createInviteClient({
    required SipRequest request,
    required Uint8List requestBytes,
    required Endpoint destination,
  }) {
    final key = _clientKey(request, destination);
    final tx = InviteClientTransaction(
      key: key,
      remote: destination,
      scheduler: scheduler,
      send: send,
      request: request,
      requestBytes: requestBytes,
      timers: timersFor(destination),
      onTerminated: _remove,
    );
    _register(tx);
    return tx;
  }

  /// Create + start a non-INVITE client transaction.
  NonInviteClientTransaction startNonInviteClient({
    required SipRequest request,
    required Uint8List requestBytes,
    required Endpoint destination,
  }) {
    final tx = createNonInviteClient(
      request: request,
      requestBytes: requestBytes,
      destination: destination,
    );
    tx.start();
    return tx;
  }

  /// Construct + register a non-INVITE client transaction WITHOUT
  /// starting it. See [createInviteClient] for motivation.
  NonInviteClientTransaction createNonInviteClient({
    required SipRequest request,
    required Uint8List requestBytes,
    required Endpoint destination,
  }) {
    final key = _clientKey(request, destination);
    final tx = NonInviteClientTransaction(
      key: key,
      remote: destination,
      scheduler: scheduler,
      send: send,
      requestBytes: requestBytes,
      timers: timersFor(destination),
      onTerminated: _remove,
    );
    _register(tx);
    return tx;
  }

  // ---------------- server side ----------------

  /// Create a server transaction for [request] arriving from [source].
  /// Pick the right kind based on method.
  ServerTransaction createServerTransaction(
    SipRequest request,
    Endpoint source,
  ) {
    final key = TransactionKey.forRequest(request);
    if (key == null) {
      throw StateError('cannot create server tx: non-RFC-3261 request');
    }
    final ServerTransaction tx = request.method == 'INVITE'
        ? InviteServerTransaction(
            key: key,
            remote: source,
            scheduler: scheduler,
            send: send,
            request: request,
            timers: timersFor(source),
            onTerminated: _remove,
          )
        : NonInviteServerTransaction(
            key: key,
            remote: source,
            scheduler: scheduler,
            send: send,
            request: request,
            timers: timersFor(source),
            onTerminated: _remove,
          );
    _register(tx);
    return tx;
  }

  // ---------------- inbound dispatch ----------------

  /// Route an inbound parsed message. Returns:
  /// - `true` if the message was absorbed by an existing transaction.
  /// - `false` if it was a brand-new request and the TU's
  ///   [NewServerTransactionHook] should handle it.
  bool handle(InboundSipMessage inbound) {
    final msg = inbound.message;
    if (msg is SipResponse) {
      return _handleResponse(msg, inbound.source);
    } else if (msg is SipRequest) {
      return _handleRequest(msg, inbound);
    }
    return false;
  }

  bool _handleRequest(SipRequest req, InboundSipMessage inbound) {
    final key = TransactionKey.forRequest(req);
    if (key == null) {
      // Non-compliant request: surface to TU as a new request so it
      // can choose to reject (most stacks 400 it).
      _onNewServerRequest?.call(inbound);
      return false;
    }
    final existing = _txs[key];
    if (existing is ServerTransaction) {
      existing.receiveRequest(req, inbound.message.buffer);
      return true;
    }
    // New request — TU creates the server tx via createServerTransaction
    // inside the hook.
    _onNewServerRequest?.call(inbound);
    return false;
  }

  bool _handleResponse(SipResponse resp, Endpoint source) {
    // Client tx matching: we don't know the original sent-by here,
    // so we try every active client tx whose branch+method matches.
    final vias = resp.parseVias();
    if (vias.isEmpty) return false;
    final top = vias.first;
    final branch = top.branch;
    if (branch == null) return false;
    final cseqHeader = resp.firstHeader('cseq');
    if (cseqHeader == null) return false;
    final cseq = CSeqHeader.parse(cseqHeader.value());
    for (final tx in _txs.values) {
      if (tx is! ClientTransaction) continue;
      if (tx.key.branch == branch && tx.key.method == cseq.method) {
        tx.receiveResponse(resp);
        return true;
      }
    }
    return false;
  }

  // ---------------- bookkeeping ----------------

  void _register(Transaction tx) {
    final existing = _txs[tx.key];
    if (existing != null && !existing.isTerminated) {
      throw StateError('duplicate transaction key: ${tx.key}');
    }
    _txs[tx.key] = tx;
  }

  void _remove(Transaction tx) {
    final current = _txs[tx.key];
    if (identical(current, tx)) _txs.remove(tx.key);
  }

  TransactionKey _clientKey(SipRequest request, Endpoint destination) {
    final vias = request.parseVias();
    if (vias.isEmpty) {
      throw ArgumentError('outgoing request must already carry a top Via');
    }
    final top = vias.first;
    final branch = top.branch;
    if (branch == null || !branch.startsWith('z9hG4bK')) {
      throw ArgumentError('top Via branch must be RFC-3261 (z9hG4bK...)');
    }
    return TransactionKey(
      branch: branch,
      sentByHost: top.host,
      sentByPort: top.port ?? destination.port,
      method: request.method,
    );
  }

  /// Tear down all active transactions and clear the table.
  Future<void> shutdown() async {
    final all = _txs.values.toList();
    _txs.clear();
    for (final tx in all) {
      tx.terminate();
    }
  }
}
