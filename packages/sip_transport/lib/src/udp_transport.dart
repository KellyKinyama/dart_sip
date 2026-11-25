import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:sip_core/sip_core.dart';

import 'endpoint.dart';
import 'inbound.dart';
import 'transport.dart';
import 'transport_error.dart';

/// Recommended max SIP-over-UDP message size before fragmentation
/// concerns kick in (RFC 3261 §18.1.1 suggests switching to TCP at
/// 1300 bytes for safety; the kernel will happily fragment beyond MTU).
const int sipUdpMtuTarget = 1300;

/// Hard upper bound on inbound datagram size we'll accept before
/// dropping. SIP messages above ~64KB are pathological / abusive on UDP.
const int _inboundHardLimit = 65535;

/// Minimum number of bytes a SIP message could possibly be (`SIP/2.0`
/// or a method+space+URI+space+`SIP/2.0`+CRLF + blank line ≈ tens of
/// bytes; we reject far below that as obvious noise / probes).
const int _inboundSoftFloor = 16;

/// A single-Isolate UDP SIP transport. Owns one [RawDatagramSocket],
/// parses datagrams in place, and surfaces them via [incoming].
///
/// Multi-Isolate fan-out lands in a separate type built on top of this
/// (worker Isolates parse in parallel, this layer just owns the socket).
final class UdpSipTransport implements SipTransport {
  UdpSipTransport({required this.bindAddress, required this.bindPort});

  /// Convenience: bind to all interfaces (IPv4) on [port].
  factory UdpSipTransport.anyIPv4({int port = 5060}) =>
      UdpSipTransport(bindAddress: InternetAddress.anyIPv4, bindPort: port);

  final InternetAddress bindAddress;
  final int bindPort;

  static const SipParser _parser = SipParser();

  RawDatagramSocket? _socket;
  Endpoint? _local;
  StreamController<InboundSipMessage>? _incoming;
  StreamController<TransportEvent>? _events;
  StreamSubscription<RawSocketEvent>? _sub;
  var _started = false;
  var _closed = false;

  @override
  Endpoint get localEndpoint {
    final l = _local;
    if (l == null) throw StateError('transport not started');
    return l;
  }

  @override
  Stream<InboundSipMessage> get incoming {
    final c = _incoming;
    if (c == null) throw StateError('transport not started');
    return c.stream;
  }

  @override
  Stream<TransportEvent> get events {
    final c = _events;
    if (c == null) throw StateError('transport not started');
    return c.stream;
  }

  @override
  Future<void> start() async {
    if (_started) throw StateError('UdpSipTransport already started');
    if (_closed) throw StateError('UdpSipTransport was closed');
    _started = true;
    _incoming = StreamController<InboundSipMessage>.broadcast();
    _events = StreamController<TransportEvent>.broadcast();
    final socket = await RawDatagramSocket.bind(bindAddress, bindPort);
    _socket = socket;
    _local = Endpoint(
      address: socket.address,
      port: socket.port,
      protocol: TransportProtocol.udp,
    );
    _sub = socket.listen(_onSocketEvent, onError: _onSocketError);
  }

  void _onSocketEvent(RawSocketEvent event) {
    if (event == RawSocketEvent.write) {
      _flushSendQueue();
      return;
    }
    if (event != RawSocketEvent.read) return;
    final socket = _socket;
    if (socket == null) return;
    final dgram = socket.receive();
    if (dgram == null) return;

    final src = Endpoint(
      address: dgram.address,
      port: dgram.port,
      protocol: TransportProtocol.udp,
    );

    final data = dgram.data;

    // RFC 5626 / 3261 keep-alive: a bare CRLFCRLF (or single CRLF) ping
    // is legal and must short-circuit the size check below.
    if (_isKeepAlive(data)) return;

    if (data.length < _inboundSoftFloor || data.length > _inboundHardLimit) {
      _events?.add(
        TransportParseError(
          source: src,
          error: 'datagram size ${data.length} outside accepted range',
          bytesReceived: data.length,
        ),
      );
      return;
    }

    final SipMessage parsed;
    try {
      parsed = _parser.parse(data);
    } on SipParseError catch (e) {
      _events?.add(
        TransportParseError(source: src, error: e, bytesReceived: data.length),
      );
      return;
    }

    _incoming?.add(
      InboundSipMessage(
        message: parsed,
        source: src,
        local: _local!,
        receivedAt: DateTime.now(),
      ),
    );
  }

  void _onSocketError(Object error, StackTrace st) {
    final endpoint =
        _local ??
        Endpoint(
          address: InternetAddress.anyIPv4,
          port: 0,
          protocol: TransportProtocol.udp,
        );
    _events?.add(
      TransportParseError(source: endpoint, error: error, bytesReceived: 0),
    );
  }

  static bool _isKeepAlive(List<int> d) {
    // CRLFCRLF
    if (d.length == 4 &&
        d[0] == 0x0D &&
        d[1] == 0x0A &&
        d[2] == 0x0D &&
        d[3] == 0x0A) {
      return true;
    }
    // CRLF
    if (d.length == 2 && d[0] == 0x0D && d[1] == 0x0A) return true;
    return false;
  }

  @override
  Future<void> send(List<int> bytes, Endpoint destination) {
    final socket = _socket;
    if (socket == null) throw StateError('transport not started');
    if (destination.protocol != TransportProtocol.udp) {
      throw TransportError(
        'UdpSipTransport cannot send to ${destination.protocol.token}',
      );
    }
    final datagram = _QueuedDatagram(bytes, destination);
    _sendQueue.add(datagram);
    if (_sendQueue.length == 1) _flushSendQueue();
    return datagram.sent.future;
  }

  // RawDatagramSocket.send is non-blocking and returns 0 when the socket
  // cannot take the datagram yet. On Windows that happens for most
  // back-to-back sends (e.g. a 200 to CANCEL and the 487 after it), and
  // the datagram is otherwise lost. Unsent datagrams wait here, in order,
  // until the socket reports it is writable again.
  final Queue<_QueuedDatagram> _sendQueue = Queue<_QueuedDatagram>();

  void _flushSendQueue() {
    final socket = _socket;
    if (socket == null) return;
    while (_sendQueue.isNotEmpty) {
      final next = _sendQueue.first;
      final int written;
      try {
        written = socket.send(
          next.bytes,
          next.destination.address,
          next.destination.port,
        );
      } catch (e, st) {
        _sendQueue.removeFirst();
        next.sent.completeError(e, st);
        continue;
      }
      if (written == 0) {
        socket.writeEventsEnabled = true;
        return;
      }
      _sendQueue.removeFirst();
      if (written != next.bytes.length) {
        _events?.add(
          TransportSendShortWrite(
            destination: next.destination,
            intended: next.bytes.length,
            written: written,
          ),
        );
      }
      next.sent.complete();
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sub?.cancel();
    _sub = null;
    // Datagrams still waiting for the socket are dropped, as they would
    // be by the network; their senders are released rather than failed.
    for (final pending in _sendQueue) {
      pending.sent.complete();
    }
    _sendQueue.clear();
    _socket?.close();
    _socket = null;
    await _incoming?.close();
    await _events?.close();
    _incoming = null;
    _events = null;
  }
}

final class _QueuedDatagram {
  _QueuedDatagram(this.bytes, this.destination);

  final List<int> bytes;
  final Endpoint destination;
  final Completer<void> sent = Completer<void>();
}
