import 'dart:async';

import 'endpoint.dart';
import 'inbound.dart';
import 'transport.dart';

/// Chooses which lanes receive an inbound message. Return an empty
/// iterable to drop it.
typedef SipDemuxRouter<K> = Iterable<K> Function(InboundSipMessage message);

/// Splits one [SipTransport]'s inbound traffic into named lanes.
///
/// Each lane is a [SipTransport] view. It sees only the messages that
/// [router] assigns to it, sends through the shared inner transport,
/// and reports the inner transport's endpoint. Use it when several
/// components that each expect to own a transport (registrar, B2BUA
/// legs, presence server, …) must share one socket.
///
/// The demux does not own the inner transport. Start and close the
/// inner transport separately. [start] only begins consuming its
/// streams. Lane `start()` and `close()` affect the lane alone.
final class SipTransportDemux<K extends Object> {
  SipTransportDemux({
    required this.inner,
    required SipDemuxRouter<K> router,
    void Function(Object error, StackTrace stack)? onError,
  }) : _router = router,
       _onError = onError;

  final SipTransport inner;
  final SipDemuxRouter<K> _router;
  final void Function(Object, StackTrace)? _onError;

  final Map<K, _DemuxLane<K>> _lanes = <K, _DemuxLane<K>>{};
  StreamSubscription<InboundSipMessage>? _incomingSub;
  StreamSubscription<TransportEvent>? _eventsSub;
  var _started = false;
  var _stopped = false;

  /// The lane for [key], created on first use. Messages routed to a
  /// key whose lane was never requested are dropped.
  SipTransport lane(K key) {
    if (_stopped) throw StateError('SipTransportDemux is stopped');
    return _lanes.putIfAbsent(key, () => _DemuxLane<K>(this));
  }

  /// Subscribe to the inner transport. Throws if called twice.
  void start() {
    if (_started) throw StateError('SipTransportDemux already started');
    if (_stopped) throw StateError('SipTransportDemux is stopped');
    _started = true;
    _incomingSub = inner.incoming.listen(_dispatch);
    _eventsSub = inner.events.listen((event) {
      for (final lane in _lanes.values) {
        lane._addEvent(event);
      }
    });
  }

  /// Unsubscribe from the inner transport and close every lane.
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await _incomingSub?.cancel();
    await _eventsSub?.cancel();
    for (final lane in _lanes.values) {
      await lane.close();
    }
  }

  void _dispatch(InboundSipMessage message) {
    final Iterable<K> keys;
    try {
      keys = _router(message);
    } catch (e, st) {
      _onError?.call(e, st);
      return;
    }
    for (final key in keys) {
      _lanes[key]?._addMessage(message);
    }
  }
}

final class _DemuxLane<K extends Object> implements SipTransport {
  _DemuxLane(this._demux);

  final SipTransportDemux<K> _demux;
  final StreamController<InboundSipMessage> _incoming =
      StreamController<InboundSipMessage>.broadcast();
  final StreamController<TransportEvent> _events =
      StreamController<TransportEvent>.broadcast();
  var _started = false;
  var _closed = false;

  @override
  Endpoint get localEndpoint => _demux.inner.localEndpoint;

  @override
  Stream<InboundSipMessage> get incoming => _incoming.stream;

  @override
  Stream<TransportEvent> get events => _events.stream;

  @override
  Future<void> start() async {
    if (_started) throw StateError('demux lane already started');
    _started = true;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _incoming.close();
    await _events.close();
  }

  @override
  Future<void> send(List<int> bytes, Endpoint destination) {
    if (_closed) throw StateError('demux lane is closed');
    return _demux.inner.send(bytes, destination);
  }

  void _addMessage(InboundSipMessage message) {
    if (!_closed) _incoming.add(message);
  }

  void _addEvent(TransportEvent event) {
    if (!_closed) _events.add(event);
  }
}
