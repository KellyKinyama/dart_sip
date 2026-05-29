import 'dart:math';
import 'dart:typed_data';

import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';

import 'policy.dart';
import 'transport.dart';

/// In-memory packet switch shared by a set of [VirtualSipTransport]
/// endpoints. Holds the active [NetworkPolicy], a seeded [Random], and
/// the [Scheduler] used to delay deliveries.
///
/// The network is intentionally tiny: it just looks up the destination
/// transport by [Endpoint], applies the policy, and `scheduler.schedule`s
/// a delivery callback. Destinations that aren't bound silently
/// black-hole — that mirrors how UDP behaves on a closed port.
final class VirtualNetwork {
  VirtualNetwork({
    required this.scheduler,
    this.policy = NetworkPolicy.ideal,
    int seed = 0xC0FFEE,
  }) : _rnd = Random(seed);

  final Scheduler scheduler;
  NetworkPolicy policy;
  Random _rnd;

  final Map<Endpoint, VirtualSipTransport> _bound =
      <Endpoint, VirtualSipTransport>{};

  /// Per-(src,dst) counters of packets the network handled, useful for
  /// asserting "exactly one delivery" / "retransmits absorbed" in tests.
  final Map<({Endpoint src, Endpoint dst}), int> _sendCounts =
      <({Endpoint src, Endpoint dst}), int>{};
  final Map<({Endpoint src, Endpoint dst}), int> _deliveredCounts =
      <({Endpoint src, Endpoint dst}), int>{};
  final Map<({Endpoint src, Endpoint dst}), int> _droppedCounts =
      <({Endpoint src, Endpoint dst}), int>{};

  /// Reseed the network's RNG. Lets a test rewind or fork randomness
  /// without rebuilding the topology.
  void reseed(int seed) {
    _rnd = Random(seed);
  }

  int sendCount(Endpoint src, Endpoint dst) =>
      _sendCounts[(src: src, dst: dst)] ?? 0;
  int deliveredCount(Endpoint src, Endpoint dst) =>
      _deliveredCounts[(src: src, dst: dst)] ?? 0;
  int droppedCount(Endpoint src, Endpoint dst) =>
      _droppedCounts[(src: src, dst: dst)] ?? 0;

  void resetCounts() {
    _sendCounts.clear();
    _deliveredCounts.clear();
    _droppedCounts.clear();
  }

  /// Bind a freshly-constructed transport to this network. Called from
  /// [VirtualSipTransport.start].
  void register(VirtualSipTransport transport) {
    final ep = transport.localEndpoint;
    if (_bound.containsKey(ep)) {
      throw StateError('endpoint already bound: $ep');
    }
    _bound[ep] = transport;
  }

  /// Detach a transport. Called from [VirtualSipTransport.close].
  void unregister(VirtualSipTransport transport) {
    _bound.remove(transport.localEndpoint);
  }

  /// Currently-bound endpoints. Cheap snapshot for diagnostics.
  Iterable<Endpoint> get boundEndpoints => _bound.keys;

  /// Enqueue a packet for delivery. Applies loss / dup / latency /
  /// MTU. Safe to call even when `dst` is not bound (black-hole).
  void enqueue(Endpoint src, Endpoint dst, Uint8List bytes) {
    final key = (src: src, dst: dst);
    _sendCounts[key] = (_sendCounts[key] ?? 0) + 1;

    if (bytes.length > policy.mtu) {
      _droppedCounts[key] = (_droppedCounts[key] ?? 0) + 1;
      return;
    }

    final target = _bound[dst];
    if (target == null) {
      _droppedCounts[key] = (_droppedCounts[key] ?? 0) + 1;
      return;
    }

    if (_rnd.nextDouble() < policy.loss) {
      _droppedCounts[key] = (_droppedCounts[key] ?? 0) + 1;
      return;
    }

    _scheduleDelivery(src, dst, target, bytes);

    if (_rnd.nextDouble() < policy.dupRate) {
      _scheduleDelivery(src, dst, target, bytes);
    }
  }

  void _scheduleDelivery(
    Endpoint src,
    Endpoint dst,
    VirtualSipTransport target,
    Uint8List bytes,
  ) {
    final delay = _drawLatency();
    scheduler.schedule(delay, () {
      final key = (src: src, dst: dst);
      _deliveredCounts[key] = (_deliveredCounts[key] ?? 0) + 1;
      target.deliver(src, bytes);
    });
  }

  Duration _drawLatency() {
    final lo = policy.minLatency.inMicroseconds;
    final hi = policy.maxLatency.inMicroseconds;
    if (hi <= lo) return Duration(microseconds: lo);
    final span = hi - lo;
    return Duration(microseconds: lo + _rnd.nextInt(span + 1));
  }
}
