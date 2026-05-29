import 'dart:math';

import 'destination.dart';

/// Picks one healthy [Destination] from a pool using SRV-style
/// `priority` (lower wins, ties go to weighted random) and `weight`
/// (relative within a priority band).
///
/// The picker is stateless and re-reads the destinations list on
/// every call so callers can mutate `healthy` flags out-of-band
/// (e.g. via [OptionsProber]) without rebuilding it.
final class WeightedPicker {
  WeightedPicker(this._destinations);

  final List<Destination> _destinations;

  /// Returns a healthy destination, or `null` when none are available.
  Destination? pick(Random rng) {
    final healthy = _destinations.where((d) => d.healthy).toList();
    if (healthy.isEmpty) return null;
    // Lowest priority value wins outright.
    healthy.sort((a, b) => a.priority.compareTo(b.priority));
    final top = healthy.first.priority;
    final band = healthy.where((d) => d.priority == top).toList();
    if (band.length == 1) return band.single;
    final total = band.fold<int>(0, (s, d) => s + d.weight);
    var roll = rng.nextInt(total);
    for (final d in band) {
      if (roll < d.weight) return d;
      roll -= d.weight;
    }
    return band.last; // unreachable, defensive
  }
}
