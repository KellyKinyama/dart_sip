import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_core/sip_core.dart';

import 'dialog_state.dart';

/// A SIP dialog (RFC 3261 §12).
///
/// Construct one with [Dialog.uasFromRequest] when this end is acting
/// as UAS for an incoming INVITE, or with [Dialog.uacFromResponse]
/// when this end is the UAC and a 1xx-with-tag or 2xx INVITE response
/// has arrived. Both constructors stamp the role-appropriate local /
/// remote URIs and tags, reverse the Record-Route header field per
/// §12.1.{1,2}, and seed the local / remote sequence numbers.
///
/// Once established the dialog carries enough state to mint further
/// in-dialog requests through [buildRequest], which honors loose and
/// strict route handling per §12.2.1.1 and the target-refresh rule of
/// §12.2.1.1 / §12.2.2 (see [updateRemoteTarget]).
final class Dialog {
  Dialog._({
    required this.id,
    required this.role,
    required this.localUri,
    required this.remoteUri,
    required NameAddr remoteTarget,
    required List<NameAddr> routeSet,
    required this.secure,
    required int localSeq,
    required int remoteSeq,
    DialogState state = DialogState.early,
  })  : _remoteTarget = remoteTarget,
        _routeSet = List<NameAddr>.unmodifiable(routeSet),
        _localSeq = localSeq,
        _remoteSeq = remoteSeq,
        _state = state;

  final DialogId id;
  final DialogRole role;

  /// Address-of-record we identify as. Carries no tag — the dialog
  /// tag lives on [id].localTag and is stamped onto the From / To
  /// header by [buildRequest].
  final NameAddr localUri;

  /// Address-of-record of the peer.
  final NameAddr remoteUri;

  /// `true` when the dialog was established over a transport that
  /// satisfies the RFC 3261 §12.1 "secure" test (TLS, or sips: URIs
  /// throughout). Currently caller-supplied.
  final bool secure;

  NameAddr _remoteTarget;
  final List<NameAddr> _routeSet;
  int _localSeq;
  int _remoteSeq;
  DialogState _state;

  String get callId => id.callId;
  String get localTag => id.localTag;
  String get remoteTag => id.remoteTag;

  NameAddr get remoteTarget => _remoteTarget;
  List<NameAddr> get routeSet => _routeSet;
  int get localSeq => _localSeq;
  int get remoteSeq => _remoteSeq;
  DialogState get state => _state;

  /// Promote an [DialogState.early] dialog to [DialogState.confirmed].
  /// Called on receipt (UAC) or transmission (UAS) of the first 2xx
  /// final response to the dialog-creating request.
  void confirm() {
    if (_state == DialogState.terminated) {
      throw StateError('cannot confirm a terminated dialog');
    }
    _state = DialogState.confirmed;
  }

  /// Move to [DialogState.terminated]. Idempotent.
  void terminate() {
    _state = DialogState.terminated;
  }

  /// Update the remote target from a Contact header (target refresh,
  /// RFC 3261 §12.2.1.1 / §12.2.2). Applies to mid-dialog re-INVITE,
  /// UPDATE, and the 2xx responses to them.
  void updateRemoteTarget(NameAddr contact) {
    _remoteTarget = contact;
  }

  /// Validate and record the CSeq of an incoming in-dialog request
  /// (RFC 3261 §12.2.2). Throws [StateError] when the sequence is
  /// not strictly greater than the highest previously received.
  void noteIncomingCSeq(int sequence) {
    if (_remoteSeq != 0 && sequence <= _remoteSeq) {
      throw StateError(
        'out-of-order in-dialog CSeq: got $sequence, last was $_remoteSeq',
      );
    }
    _remoteSeq = sequence;
  }

  /// Construct a UAS-side dialog from an incoming INVITE (or other
  /// dialog-creating request) per RFC 3261 §12.1.1.
  ///
  /// [localTag] is the To-tag we will return on responses (and stamp
  /// onto outgoing in-dialog requests as our From-tag).
  static Dialog uasFromRequest(
    SipRequest request, {
    required String localTag,
    bool secure = false,
  }) {
    final from = request.parseFrom();
    final to = request.parseTo();
    final callId = request.callId;
    final cseq = request.parseCSeq();
    final remoteTag = from.tag;
    if (callId == null) {
      throw ArgumentError.value(
        request,
        'request',
        'missing Call-ID',
      );
    }
    if (remoteTag == null || remoteTag.isEmpty) {
      throw ArgumentError.value(
        request,
        'request',
        'dialog-creating request must carry a From-tag',
      );
    }
    final contacts = request.parseContacts();
    if (contacts.isEmpty) {
      throw ArgumentError.value(
        request,
        'request',
        'dialog-creating request must carry a Contact',
      );
    }
    final routeSet = _reversedRouteSet(request);
    return Dialog._(
      id: DialogId(
        callId: callId,
        localTag: localTag,
        remoteTag: remoteTag,
      ),
      role: DialogRole.uas,
      localUri: _stripTag(to),
      remoteUri: from,
      remoteTarget: contacts.first,
      routeSet: routeSet,
      secure: secure,
      localSeq: 0,
      remoteSeq: cseq.sequence,
    );
  }

  /// Construct a UAC-side dialog from a 1xx-with-tag or 2xx response
  /// to a dialog-creating request that this end sent, per
  /// RFC 3261 §12.1.2.
  static Dialog uacFromResponse(
    SipRequest originalRequest,
    SipResponse response, {
    bool secure = false,
  }) {
    final from = response.parseFrom();
    final to = response.parseTo();
    final callId = response.callId;
    final cseq = response.parseCSeq();
    final localTag = from.tag;
    final remoteTag = to.tag;
    if (callId == null) {
      throw ArgumentError.value(response, 'response', 'missing Call-ID');
    }
    if (localTag == null || localTag.isEmpty) {
      throw ArgumentError.value(
        response,
        'response',
        'response From must echo originating From-tag',
      );
    }
    if (remoteTag == null || remoteTag.isEmpty) {
      throw ArgumentError.value(
        response,
        'response',
        'dialog-establishing response must carry a To-tag',
      );
    }
    final contacts = response.parseContacts();
    if (contacts.isEmpty) {
      throw ArgumentError.value(
        response,
        'response',
        'dialog-establishing response must carry a Contact',
      );
    }
    final routeSet = _reversedRouteSet(response);
    return Dialog._(
      id: DialogId(
        callId: callId,
        localTag: localTag,
        remoteTag: remoteTag,
      ),
      role: DialogRole.uac,
      localUri: _stripTag(from),
      remoteUri: _stripTag(to),
      remoteTarget: contacts.first,
      routeSet: routeSet,
      secure: secure,
      // Subsequent in-dialog requests increment from the originating
      // request's CSeq (§12.2.1.1).
      localSeq: cseq.sequence,
      remoteSeq: 0,
    );
  }

  /// Construct an in-dialog request (RFC 3261 §12.2.1.1) and return
  /// its wire bytes. The dialog's [localSeq] is incremented unless
  /// [cseqOverride] is given (used for ACK / CANCEL which mirror an
  /// existing transaction's CSeq).
  ///
  /// The caller supplies the top [via] (the transport layer is the
  /// authority on transport / sent-by / branch). Optional [contact],
  /// [body], [contentType], and [extraHeaders] are appended.
  Uint8List buildRequest({
    required String method,
    required ViaHeader via,
    NameAddr? contact,
    List<int> body = const [],
    String? contentType,
    int? maxForwards = 70,
    int? cseqOverride,
    List<MapEntry<String, String>> extraHeaders = const [],
  }) {
    if (_state == DialogState.terminated) {
      throw StateError('cannot build a request on a terminated dialog');
    }

    final routing = _resolveRouting();
    final cseq = cseqOverride ?? (++_localSeq);

    final sb = StringBuffer()
      ..write(method)
      ..write(' ')
      ..write(routing.requestUri.toString())
      ..write(' SIP/2.0\r\n')
      ..write('Via: ')
      ..write(via.toString())
      ..write('\r\n');
    if (maxForwards != null) {
      sb
        ..write('Max-Forwards: ')
        ..write(maxForwards)
        ..write('\r\n');
    }
    for (final r in routing.routeHeaders) {
      sb
        ..write('Route: ')
        ..write(r.toString())
        ..write('\r\n');
    }
    sb
      ..write('From: ')
      ..write(_addressWithTag(localUri, localTag).toString())
      ..write('\r\n')
      ..write('To: ')
      ..write(_addressWithTag(remoteUri, remoteTag).toString())
      ..write('\r\n')
      ..write('Call-ID: ')
      ..write(callId)
      ..write('\r\n')
      ..write('CSeq: ')
      ..write(cseq)
      ..write(' ')
      ..write(method)
      ..write('\r\n');
    if (contact != null) {
      sb
        ..write('Contact: ')
        ..write(contact.toString())
        ..write('\r\n');
    }
    if (contentType != null) {
      sb
        ..write('Content-Type: ')
        ..write(contentType)
        ..write('\r\n');
    }
    for (final h in extraHeaders) {
      sb
        ..write(h.key)
        ..write(': ')
        ..write(h.value)
        ..write('\r\n');
    }
    sb
      ..write('Content-Length: ')
      ..write(body.length)
      ..write('\r\n\r\n');

    final headerBytes = utf8.encode(sb.toString());
    if (body.isEmpty) return Uint8List.fromList(headerBytes);
    final out = Uint8List(headerBytes.length + body.length)
      ..setRange(0, headerBytes.length, headerBytes)
      ..setRange(headerBytes.length, headerBytes.length + body.length, body);
    return out;
  }

  _Routing _resolveRouting() {
    if (_routeSet.isEmpty) {
      return _Routing(
        requestUri: _remoteTarget.uri,
        routeHeaders: const [],
      );
    }
    final first = _routeSet.first;
    if (first.uri.isLooseRoute) {
      // Loose routing (RFC 3261 §12.2.1.1 / §16.12.1.1).
      return _Routing(
        requestUri: _remoteTarget.uri,
        routeHeaders: _routeSet,
      );
    }
    // Strict routing fallback (§12.2.1.1, last paragraph; §16.12.1.2).
    return _Routing(
      requestUri: first.uri,
      routeHeaders: <NameAddr>[
        ..._routeSet.skip(1),
        _remoteTarget,
      ],
    );
  }

  static List<NameAddr> _reversedRouteSet(SipMessage msg) {
    final all = <NameAddr>[];
    for (final h in msg.headersOf('record-route')) {
      all.addAll(NameAddr.parseAll(h.value()));
    }
    return all.reversed.toList(growable: false);
  }

  static NameAddr _stripTag(NameAddr a) {
    if (a.tag == null) return a;
    final filtered = SipParams.fromEntries(
      a.params.entries
          .where((e) => e.key.toLowerCase() != 'tag')
          .toList(growable: false),
    );
    return NameAddr(
      displayName: a.displayName,
      uri: a.uri,
      hasAngleBrackets: a.hasAngleBrackets,
      params: filtered,
    );
  }

  static NameAddr _addressWithTag(NameAddr a, String tag) {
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

@immutable
class _Routing {
  const _Routing({required this.requestUri, required this.routeHeaders});
  final SipUri requestUri;
  final List<NameAddr> routeHeaders;
}
