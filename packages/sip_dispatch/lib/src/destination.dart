import 'package:sip_transport/sip_transport.dart';

/// A candidate next-hop for [WeightedPicker] and friends.
///
/// [weight] is an opaque positive integer governing relative pick
/// probability among siblings of equal [priority]; [priority] is a
/// classic SRV-style preference (lower wins outright). [healthy] is
/// mutated by [OptionsProber] — pickers must filter on it.
final class Destination {
  Destination({
    required this.endpoint,
    this.weight = 1,
    this.priority = 0,
    this.healthy = true,
  }) : assert(weight > 0, 'weight must be > 0'),
       assert(priority >= 0, 'priority must be >= 0');

  final Endpoint endpoint;
  final int weight;
  final int priority;

  /// Health flag. Public mutable so [OptionsProber] (or any external
  /// liveness signal) can flip it without rebuilding the destination
  /// table. This is the one piece of `Destination` that breaks
  /// immutability on purpose.
  bool healthy;

  @override
  String toString() =>
      'Destination(${endpoint.address.address}:${endpoint.port}, '
      'w=$weight, p=$priority, healthy=$healthy)';
}
