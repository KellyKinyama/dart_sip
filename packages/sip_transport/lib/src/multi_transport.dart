import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'endpoint.dart';
import 'inbound.dart';
import 'transport.dart';
import 'transport_error.dart';

/// One [SipTransport] over several listeners, at most one per
/// [TransportProtocol] (e.g. UDP and TCP on 5060, TLS on 5061, WS and WSS).
///
/// * [incoming] and [events] merge every listener.
/// * [send] picks the listener for the destination's protocol. For TCP,
///   TLS, WS and WSS that reuses the connection the peer opened, so a
///   device is reached over the flow it registered on.
/// * The top Via of every outgoing **request** is rewritten to the
///   listener actually used: its transport token (`SIP/2.0/TCP`, `WSS`,
///   ...) and sent-by (RFC 3261 §18.1.1). This assumes the top Via was
///   added by this element (true for a UA or B2BUA). Responses are sent
///   unchanged.
/// * [localEndpoint] is the first listener's.
///
/// [start] and [close] start and close every listener.
final class MultiSipTransport implements SipTransport {
  MultiSipTransport(List<SipTransport> transports, {this.advertisedHost})
    : _transports = List.unmodifiable(transports) {
    if (_transports.isEmpty) {
      throw ArgumentError.value(transports, 'transports', 'must not be empty');
    }
  }

  final List<SipTransport> _transports;

  /// Host written into rewritten Vias when a listener is bound to a
  /// wildcard address (0.0.0.0 / ::). Defaults to the bound address.
  final String? advertisedHost;

  final Map<TransportProtocol, SipTransport> _byProtocol = {};
  final StreamController<InboundSipMessage> _incoming =
      StreamController<InboundSipMessage>.broadcast();
  final StreamController<TransportEvent> _events =
      StreamController<TransportEvent>.broadcast();
  final List<StreamSubscription<Object?>> _subs = [];
  var _started = false;
  var _closed = false;

  List<SipTransport> get transports => _transports;

  @override
  Stream<InboundSipMessage> get incoming => _incoming.stream;

  @override
  Stream<TransportEvent> get events => _events.stream;

  @override
  Endpoint get localEndpoint => _transports.first.localEndpoint;

  /// The listener for [protocol], or `null`.
  SipTransport? transportFor(TransportProtocol protocol) =>
      _byProtocol[protocol];

  @override
  Future<void> start() async {
    if (_started) throw StateError('MultiSipTransport already started');
    if (_closed) throw StateError('MultiSipTransport was closed');
    _started = true;
    for (final t in _transports) {
      await t.start();
      final protocol = t.localEndpoint.protocol;
      if (_byProtocol.containsKey(protocol)) {
        throw ArgumentError('two listeners for ${protocol.token}');
      }
      _byProtocol[protocol] = t;
      _subs
        ..add(t.incoming.listen(_incoming.add))
        ..add(t.events.listen(_events.add));
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final s in _subs) {
      await s.cancel();
    }
    for (final t in _transports) {
      await t.close();
    }
    await _incoming.close();
    await _events.close();
  }

  @override
  Future<void> send(List<int> bytes, Endpoint destination) {
    final transport = _byProtocol[destination.protocol];
    if (transport == null) {
      throw TransportError('no listener for ${destination.protocol.token}');
    }
    return transport.send(
      rewriteTopVia(bytes, transport.localEndpoint, advertisedHost),
      destination,
    );
  }

  /// Returns [bytes] with the top Via's sent-protocol and sent-by set to
  /// [via]. Responses and messages without a Via come back unchanged.
  static List<int> rewriteTopVia(
    List<int> bytes,
    Endpoint via,
    String? advertisedHost,
  ) {
    // Only the header block is inspected; ASCII per RFC 3261 §7.
    final headerEnd = _indexOf(bytes, const [13, 10, 13, 10]);
    final head = latin1.decode(
      bytes.sublist(0, headerEnd < 0 ? bytes.length : headerEnd),
    );
    if (head.startsWith('SIP/')) return bytes;
    final match = _topVia.firstMatch(head);
    if (match == null) return bytes;
    final host = via.address.isAnyAddress
        ? (advertisedHost ?? via.address.address)
        : via.address.address;
    final hostPort = via.isIPv6 && advertisedHost == null
        ? '[$host]:${via.port}'
        : '$host:${via.port}';
    final replaced = head.replaceRange(
      match.start,
      match.end,
      '${match.group(1)}SIP/2.0/${via.protocol.token} $hostPort',
    );
    return [
      ...latin1.encode(replaced),
      if (headerEnd >= 0) ...bytes.sublist(headerEnd),
    ];
  }

  // Start of the first Via header value: name, sent-protocol and sent-by
  // up to the first parameter, comma or line end.
  static final RegExp _topVia = RegExp(
    r'(\r\n(?:Via|v)[ \t]*:[ \t]*)SIP[ \t]*/[ \t]*2\.0[ \t]*/[ \t]*[A-Za-z]+[ \t]+[^;,\r\n]+',
    caseSensitive: false,
  );

  static int _indexOf(List<int> haystack, List<int> needle) {
    outer:
    for (var i = 0; i + needle.length <= haystack.length; i++) {
      for (var j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) continue outer;
      }
      return i;
    }
    return -1;
  }
}

extension on InternetAddress {
  bool get isAnyAddress =>
      this == InternetAddress.anyIPv4 || this == InternetAddress.anyIPv6;
}
