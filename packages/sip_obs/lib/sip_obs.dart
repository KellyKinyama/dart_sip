/// Observability surface for dart_sip.
///
/// Two independent sub-modules:
///
/// * [Hep3Encoder] / [Hep3Emitter] — encode and ship SIP packets in
///   HEP3 (Homer Encapsulation Protocol v3) to a capture server.
/// * [MetricsRegistry], [Counter], [Gauge], [Histogram] — in-memory
///   metrics with a Prometheus text-format exposer
///   ([formatExposition]) and an optional [MetricsServer] HTTP
///   endpoint.
///
/// No external Dart dependencies — built on `dart:io`,
/// `dart:typed_data`, and the workspace's own sip_* packages.
library;

export 'src/hep3.dart';
export 'src/metrics.dart';
export 'src/metrics_server.dart';
