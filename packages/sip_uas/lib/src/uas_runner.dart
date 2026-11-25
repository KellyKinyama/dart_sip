import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transport/sip_transport.dart';

import 'uas_context.dart';
import 'uas_reply.dart';

/// Top-level UAS dispatcher (RFC 3261 §8.2 / §12).
///
/// Subscribes to a [SipTransport], routes incoming SIP requests to
/// per-method handlers, serializes the resulting [UasReply] (stamping
/// the dialog's local tag onto To when required), and maintains the
/// [DialogStore] across dialog creation, target refresh, and
/// termination.
///
/// Out of scope (deferred): UAC initiation, transaction retransmissions
/// (callers can layer `sip_transaction` underneath), forking, and
/// CANCEL matching.
final class UasRunner {
  UasRunner({
    required this.transport,
    required this.dialogStore,
    required this.localContact,
    this.onInvite,
    this.onAck,
    this.onInDialogRequest,
    this.onNonDialogRequest,
    this.onError,
    String Function()? localTagGenerator,
    Random? random,
  }) : _localTagGenerator =
            localTagGenerator ?? _defaultTagGenerator(random ?? Random.secure());

  final SipTransport transport;
  final DialogStore dialogStore;

  /// Contact stamped on responses we generate (and supplied as the
  /// local Contact in created dialogs). Typically the address at which
  /// this UAS is reachable.
  final NameAddr localContact;

  final UasInviteHandler? onInvite;
  final UasAckHandler? onAck;
  final UasInDialogHandler? onInDialogRequest;
  final UasNonDialogHandler? onNonDialogRequest;
  final void Function(Object error, StackTrace stack)? onError;

  final String Function() _localTagGenerator;

  StreamSubscription<InboundSipMessage>? _sub;
  var _started = false;
  var _stopped = false;

  Future<void> start() async {
    if (_started) throw StateError('UasRunner already started');
    if (_stopped) throw StateError('UasRunner already stopped');
    _started = true;
    _sub = transport.incoming.listen(_dispatch);
  }

  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await _sub?.cancel();
    _sub = null;
  }

  Future<void> _dispatch(InboundSipMessage inbound) async {
    final msg = inbound.message;
    if (msg is! SipRequest) return; // Responses are not for the UAS.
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
      await _sendReply(
        inbound,
        UasReply.status(400, 'Bad Request'),
      );
      return;
    }

    // In-dialog if the request carries a To-tag we recognise. CANCEL is
    // matched to its INVITE by transaction, never by dialog (RFC 3261
    // §9.2), even when a client wrongly copies a provisional's To-tag.
    final toTag = to.tag;
    final fromTag = from.tag;
    if (req.method != 'CANCEL' &&
        toTag != null &&
        toTag.isNotEmpty &&
        fromTag != null) {
      final id = DialogId(
        callId: callId,
        localTag: toTag,
        remoteTag: fromTag,
      );
      final dialog = dialogStore.get(id);
      if (dialog == null) {
        // RFC 3261 §12.2.2 — no matching dialog → 481.
        if (req.method == 'ACK') return;
        await _sendReply(
          inbound,
          UasReply.status(481, 'Call/Transaction Does Not Exist'),
        );
        return;
      }
      await _dispatchInDialog(inbound, req, dialog);
      return;
    }

    // Dialog-creating request (or non-dialog request without a To-tag).
    switch (req.method) {
      case 'INVITE':
        await _dispatchInvite(inbound, req);
      case 'ACK':
        // Stray ACK without a tag — drop silently per §17.2.1.
        return;
      default:
        final handler = onNonDialogRequest;
        if (handler == null) {
          await _sendReply(
            inbound,
            UasReply.status(405, 'Method Not Allowed'),
          );
          return;
        }
        final reply = await handler(inbound);
        await _sendReply(inbound, reply);
    }
  }

  Future<void> _dispatchInDialog(
    InboundSipMessage inbound,
    SipRequest req,
    Dialog dialog,
  ) async {
    final method = req.method;
    final cseq = req.parseCSeq().sequence;

    if (method == 'ACK') {
      // ACK does not carry a response; CSeq matches the original
      // INVITE, so skip the monotonic check.
      if (dialog.state == DialogState.early) dialog.confirm();
      await onAck?.call(dialog, inbound);
      return;
    }

    try {
      dialog.noteIncomingCSeq(cseq);
    } on StateError {
      await _sendReply(
        inbound,
        UasReply.status(500, 'Server Internal Error'),
        dialog: dialog,
      );
      return;
    }

    // Target refresh on re-INVITE / UPDATE (§12.2.2).
    if (method == 'INVITE' || method == 'UPDATE') {
      final contacts = req.parseContacts();
      if (contacts.isNotEmpty) dialog.updateRemoteTarget(contacts.first);
    }

    final handler = onInDialogRequest;
    final reply = handler == null
        ? UasReply.status(405, 'Method Not Allowed')
        : await handler(dialog, inbound);
    await _sendReply(inbound, reply, dialog: dialog);

    if (method == 'BYE' &&
        reply is UasStatusReply &&
        reply.isSuccess) {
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
      await _sendReply(
        inbound,
        UasReply.status(501, 'Not Implemented'),
      );
      return;
    }

    final localTag = _localTagGenerator();
    final Dialog dialog;
    try {
      dialog = Dialog.uasFromRequest(
        req,
        localTag: localTag,
        secure: inbound.source.protocol == TransportProtocol.tls ||
            inbound.source.protocol == TransportProtocol.wss,
      );
    } on ArgumentError {
      await _sendReply(inbound, UasReply.status(400, 'Bad Request'));
      return;
    }

    final ctx = UasInviteContext.internal(
      dialog: dialog,
      sendProvisional: (reply) => _sendReply(inbound, reply, dialog: dialog),
    );
    final reply = await handler(inbound, ctx);
    if (reply is UasStatusReply && reply.isProvisional) {
      throw StateError(
        'INVITE handler must return a final response, not a provisional',
      );
    }
    await _sendReply(inbound, reply, dialog: dialog);

    if (reply is UasStatusReply) {
      if (reply.isSuccess) {
        dialog.confirm();
        dialogStore.put(dialog);
      }
      // Final non-2xx ends the dialog; nothing to store.
    }
  }

  /// Serialize [reply] to wire bytes and forward via the transport.
  /// Stamps the dialog's local tag onto To (except on 100 Trying).
  Future<void> _sendReply(
    InboundSipMessage inbound,
    UasReply reply, {
    Dialog? dialog,
  }) async {
    if (reply is UasNoReply) return;
    if (reply is! UasStatusReply) return;
    final req = inbound.message as SipRequest;
    final bytes = buildResponse(
      request: req,
      reply: reply,
      localTag: _tagFor(reply, dialog),
      defaultContact: localContact,
    );
    await transport.send(bytes, inbound.source);
  }

  String? _tagFor(UasStatusReply reply, Dialog? dialog) {
    if (reply.code == 100) return null;
    return dialog?.localTag;
  }

  /// Build the wire bytes for a UAS response. Public so applications
  /// can pre-render responses outside the runner loop (e.g. for
  /// testing or non-dialog request bridges).
  static Uint8List buildResponse({
    required SipRequest request,
    required UasStatusReply reply,
    String? localTag,
    NameAddr? defaultContact,
  }) {
    final sb = StringBuffer()
      ..write('SIP/2.0 ')
      ..write(reply.code)
      ..write(' ')
      ..write(reply.reason)
      ..write('\r\n');
    for (final via in request.headersOf('via')) {
      sb
        ..write('Via: ')
        ..write(via.value())
        ..write('\r\n');
    }
    sb
      ..write('From: ')
      ..write(request.firstHeader('from')!.value())
      ..write('\r\n');

    final to = request.parseTo();
    if (localTag != null && to.tag == null) {
      sb
        ..write('To: ')
        ..write(_withTag(to, localTag).toString())
        ..write('\r\n');
    } else {
      sb
        ..write('To: ')
        ..write(request.firstHeader('to')!.value())
        ..write('\r\n');
    }
    sb
      ..write('Call-ID: ')
      ..write(request.callId)
      ..write('\r\n')
      ..write('CSeq: ')
      ..write(request.parseCSeq().toString())
      ..write('\r\n');

    // Record-Route echo for any 2xx response that establishes a
    // dialog so proxies see consistent routing (§16.7.5).
    if (reply.isSuccess) {
      for (final rr in request.headersOf('record-route')) {
        sb
          ..write('Record-Route: ')
          ..write(rr.value())
          ..write('\r\n');
      }
    }

    final contact = reply.contact ?? defaultContact;
    final needsContact = reply.code < 200 && reply.code > 100 ||
        reply.isSuccess ||
        reply.code == 305 ||
        reply.code == 380 ||
        (reply.code >= 300 && reply.code < 400);
    if (contact != null && needsContact) {
      sb
        ..write('Contact: ')
        ..write(contact.toString())
        ..write('\r\n');
    }
    if (reply.contentType != null) {
      sb
        ..write('Content-Type: ')
        ..write(reply.contentType)
        ..write('\r\n');
    }
    for (final h in reply.extraHeaders) {
      sb
        ..write(h.key)
        ..write(': ')
        ..write(h.value)
        ..write('\r\n');
    }
    sb
      ..write('Content-Length: ')
      ..write(reply.body.length)
      ..write('\r\n\r\n');

    final headerBytes = utf8.encode(sb.toString());
    if (reply.body.isEmpty) return Uint8List.fromList(headerBytes);
    final out = Uint8List(headerBytes.length + reply.body.length)
      ..setRange(0, headerBytes.length, headerBytes)
      ..setRange(
        headerBytes.length,
        headerBytes.length + reply.body.length,
        reply.body,
      );
    return out;
  }

  static NameAddr _withTag(NameAddr a, String tag) {
    final entries = <MapEntry<String, String?>>[
      ...a.params.entries.where((e) => e.key.toLowerCase() != 'tag'),
      MapEntry('tag', tag),
    ];
    return NameAddr(
      displayName: a.displayName,
      uri: a.uri,
      hasAngleBrackets: true,
      params: SipParams.fromEntries(entries),
    );
  }
}

String Function() _defaultTagGenerator(Random rng) {
  return () {
    final bytes = Uint8List(9);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = rng.nextInt(256);
    }
    return base64Url.encode(bytes).replaceAll('=', '');
  };
}

@visibleForTesting
String Function() defaultTagGeneratorForTests(Random rng) =>
    _defaultTagGenerator(rng);
