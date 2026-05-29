import 'dart:async';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'network.dart';

/// `SipTransport` implementation backed by a [VirtualNetwork].
///
/// Send / receive go through the network's scheduler, not real sockets,
/// so a test can `FakeScheduler.advance(...)` to deterministically
/// drive both timer firings (transaction layer) and packet arrivals
/// (transport layer) in the same tick.
final class VirtualSipTransport implements SipTransport {
  VirtualSipTransport({required this.network, required Endpoint endpoint})
    : _local = endpoint;

  final VirtualNetwork network;
  final Endpoint _local;

  final StreamController<InboundSipMessage> _incoming =
      StreamController<InboundSipMessage>.broadcast();
  final StreamController<TransportEvent> _events =
      StreamController<TransportEvent>.broadcast();

  static const SipParser _parser = SipParser();

  bool _started = false;
  bool _closed = false;

  @override
  Endpoint get localEndpoint => _local;

  @override
  Stream<InboundSipMessage> get incoming => _incoming.stream;

  @override
  Stream<TransportEvent> get events => _events.stream;

  @override
  Future<void> start() async {
    if (_started) throw StateError('VirtualSipTransport already started');
    if (_closed) throw StateError('VirtualSipTransport already closed');
    _started = true;
    network.register(this);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (_started) network.unregister(this);
    await _incoming.close();
    await _events.close();
  }

  @override
  Future<void> send(List<int> bytes, Endpoint destination) async {
    if (!_started) throw StateError('VirtualSipTransport not started');
    if (_closed) throw StateError('VirtualSipTransport is closed');
    final buf = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    network.enqueue(_local, destination, buf);
  }

  /// Called by [VirtualNetwork] when a scheduled delivery fires. Parses
  /// the bytes and dispatches an [InboundSipMessage], or surfaces a
  /// [TransportParseError] on parse failure.
  void deliver(Endpoint source, Uint8List bytes) {
    if (_closed) return;
    try {
      final msg = _parser.parse(bytes);
      _incoming.add(
        InboundSipMessage(
          message: msg,
          source: source,
          local: _local,
          receivedAt: DateTime.now(),
        ),
      );
    } on SipParseError catch (e) {
      _events.add(
        TransportParseError(
          source: source,
          error: e,
          bytesReceived: bytes.length,
        ),
      );
    }
  }
}
