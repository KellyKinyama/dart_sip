import 'package:meta/meta.dart';

/// Per-packet behaviour applied by a [VirtualNetwork] on every `send()`.
///
/// All knobs default to "ideal network": no loss, no duplication, zero
/// latency, a 1500 byte MTU. Test code dials whatever it wants to
/// exercise.
///
/// **Loss / duplication semantics.** For each `send(bytes, dst)` call,
/// the network draws one Bernoulli with parameter [loss]; if it fires
/// the packet is dropped. Otherwise the packet is scheduled for
/// delivery, and a *second* Bernoulli with parameter [dupRate]
/// independently decides whether a duplicate copy is also scheduled
/// (with its own independent latency draw).
///
/// **Latency / reordering.** Per-packet latency is sampled uniformly
/// from `[minLatency, maxLatency]`. When `minLatency == maxLatency`
/// the [VirtualNetwork] preserves FIFO between the same `(src, dst)`
/// pair (the underlying scheduler uses insertion order as a tiebreak
/// for equal fire times). Widen the window to introduce reordering.
///
/// **MTU.** Packets strictly larger than [mtu] bytes are dropped
/// without scheduling. This matches the UDP behaviour of the real
/// transport, which surfaces `TransportSendShortWrite` rather than
/// fragmenting.
@immutable
final class NetworkPolicy {
  const NetworkPolicy({
    this.loss = 0.0,
    this.dupRate = 0.0,
    this.minLatency = Duration.zero,
    this.maxLatency = Duration.zero,
    this.mtu = 1500,
  }) : assert(loss >= 0.0 && loss <= 1.0, 'loss must be in [0, 1]'),
       assert(dupRate >= 0.0 && dupRate <= 1.0, 'dupRate must be in [0, 1]'),
       assert(mtu > 0, 'mtu must be positive');

  /// Probability in `[0, 1]` that any given packet is dropped.
  final double loss;

  /// Probability in `[0, 1]` that any non-dropped packet is duplicated.
  final double dupRate;

  /// Lower bound of the uniform per-packet latency distribution.
  final Duration minLatency;

  /// Upper bound of the uniform per-packet latency distribution.
  final Duration maxLatency;

  /// Packets strictly larger than this are dropped on send.
  final int mtu;

  /// Convenience: ideal network (no loss / dup / latency).
  static const ideal = NetworkPolicy();

  NetworkPolicy copyWith({
    double? loss,
    double? dupRate,
    Duration? minLatency,
    Duration? maxLatency,
    int? mtu,
  }) {
    return NetworkPolicy(
      loss: loss ?? this.loss,
      dupRate: dupRate ?? this.dupRate,
      minLatency: minLatency ?? this.minLatency,
      maxLatency: maxLatency ?? this.maxLatency,
      mtu: mtu ?? this.mtu,
    );
  }
}
