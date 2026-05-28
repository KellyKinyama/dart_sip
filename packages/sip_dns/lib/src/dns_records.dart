import 'package:meta/meta.dart';

/// RFC 2915 NAPTR record. Only the fields SIP cares about are typed.
@immutable
final class NaptrRecord {
  const NaptrRecord({
    required this.order,
    required this.preference,
    required this.flags,
    required this.services,
    required this.regexp,
    required this.replacement,
  });

  /// Lower order is selected first.
  final int order;

  /// Within the same order, lower preference is selected first.
  final int preference;

  /// Typically "S" for SIP (terminal lookup → SRV) or "A" (terminal
  /// lookup → A/AAAA). Empty means non-terminal.
  final String flags;

  /// e.g. `SIP+D2U` (SIP over UDP), `SIP+D2T` (TCP), `SIPS+D2T`,
  /// `SIP+D2W` (WS), `SIPS+D2W` (WSS).
  final String services;

  /// Substitution expression. Not used for SIP — RFC 3263 requires
  /// empty regexp.
  final String regexp;

  /// Domain to query next (SRV when [flags] = "S").
  final String replacement;

  @override
  String toString() =>
      'NAPTR($order $preference "$flags" "$services" "$regexp" $replacement)';
}

/// RFC 2782 SRV record.
@immutable
final class SrvRecord {
  const SrvRecord({
    required this.priority,
    required this.weight,
    required this.port,
    required this.target,
  });

  /// Lower priority is tried first.
  final int priority;

  /// Within the same priority, higher weight is preferred (weighted
  /// random per RFC 2782).
  final int weight;
  final int port;
  final String target;

  @override
  String toString() => 'SRV($priority $weight $port $target)';
}
