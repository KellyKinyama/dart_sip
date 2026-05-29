import 'dart:collection';

/// Prometheus exposition format types per
/// <https://prometheus.io/docs/instrumenting/exposition_formats/>.
enum MetricType { counter, gauge, histogram }

/// Immutable label set. Stored as an ordered map so the canonical
/// `key="value",key2="value2"` projection is stable for hashing and
/// exposition.
final class Labels {
  Labels(Map<String, String> entries)
    : _entries = SplayTreeMap<String, String>.of(entries);

  static final Labels empty = Labels(const <String, String>{});

  final SplayTreeMap<String, String> _entries;

  late final String _canonical = _entries.entries
      .map((e) => '${e.key}="${_escape(e.value)}"')
      .join(',');

  Map<String, String> get asMap => UnmodifiableMapView(_entries);

  String get canonical => _canonical;

  @override
  bool operator ==(Object other) =>
      other is Labels && other._canonical == _canonical;

  @override
  int get hashCode => _canonical.hashCode;

  static String _escape(String v) {
    final sb = StringBuffer();
    for (var i = 0; i < v.length; i++) {
      final c = v.codeUnitAt(i);
      switch (c) {
        case 0x5c: // \
          sb.write(r'\\');
        case 0x22: // "
          sb.write(r'\"');
        case 0x0a: // \n
          sb.write(r'\n');
        default:
          sb.writeCharCode(c);
      }
    }
    return sb.toString();
  }
}

/// Shared base — every metric carries a name, help text, type, and
/// the set of label keys callers may stamp on samples.
sealed class Metric {
  Metric({
    required this.name,
    required this.help,
    required this.type,
    List<String> labelNames = const <String>[],
  }) : labelNames = List<String>.unmodifiable(labelNames) {
    if (!_validName.hasMatch(name)) {
      throw ArgumentError.value(name, 'name', 'invalid Prometheus metric name');
    }
    for (final l in labelNames) {
      if (!_validLabel.hasMatch(l)) {
        throw ArgumentError.value(l, 'labelNames', 'invalid label name');
      }
    }
  }

  final String name;
  final String help;
  final MetricType type;
  final List<String> labelNames;

  void writeTo(StringBuffer out);

  static final RegExp _validName = RegExp(r'^[a-zA-Z_:][a-zA-Z0-9_:]*$');
  static final RegExp _validLabel = RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$');
}

/// Monotonically-increasing counter. Use [inc] for the common case.
final class Counter extends Metric {
  Counter({required super.name, required super.help, super.labelNames})
    : super(type: MetricType.counter);

  final Map<Labels, double> _values = <Labels, double>{};

  void inc([Labels? labels, double delta = 1.0]) {
    if (delta < 0) {
      throw ArgumentError.value(delta, 'delta', 'counters cannot decrease');
    }
    final key = labels ?? Labels.empty;
    _values[key] = (_values[key] ?? 0) + delta;
  }

  double value([Labels? labels]) => _values[labels ?? Labels.empty] ?? 0;

  @override
  void writeTo(StringBuffer out) {
    out
      ..writeln('# HELP $name $help')
      ..writeln('# TYPE $name counter');
    if (_values.isEmpty) {
      out.writeln('$name 0');
      return;
    }
    for (final e in _values.entries) {
      final l = e.key.canonical;
      out.writeln(
        l.isEmpty ? '$name ${_fmt(e.value)}' : '$name{$l} ${_fmt(e.value)}',
      );
    }
  }
}

/// Set / inc / dec gauge.
final class Gauge extends Metric {
  Gauge({required super.name, required super.help, super.labelNames})
    : super(type: MetricType.gauge);

  final Map<Labels, double> _values = <Labels, double>{};

  void set(double v, [Labels? labels]) {
    _values[labels ?? Labels.empty] = v;
  }

  void inc([Labels? labels, double delta = 1.0]) {
    final key = labels ?? Labels.empty;
    _values[key] = (_values[key] ?? 0) + delta;
  }

  void dec([Labels? labels, double delta = 1.0]) => inc(labels, -delta);

  double value([Labels? labels]) => _values[labels ?? Labels.empty] ?? 0;

  @override
  void writeTo(StringBuffer out) {
    out
      ..writeln('# HELP $name $help')
      ..writeln('# TYPE $name gauge');
    if (_values.isEmpty) {
      out.writeln('$name 0');
      return;
    }
    for (final e in _values.entries) {
      final l = e.key.canonical;
      out.writeln(
        l.isEmpty ? '$name ${_fmt(e.value)}' : '$name{$l} ${_fmt(e.value)}',
      );
    }
  }
}

/// Cumulative histogram with caller-supplied bucket upper bounds.
/// Buckets are inclusive and must be strictly increasing.
final class Histogram extends Metric {
  Histogram({
    required super.name,
    required super.help,
    required List<double> buckets,
    super.labelNames,
  }) : _bucketBounds = _validateBuckets(buckets),
       super(type: MetricType.histogram);

  /// Default latency buckets (seconds), sensible for SIP transaction
  /// timing: 1ms..5s.
  static const List<double> defaultLatencyBuckets = <double>[
    0.001,
    0.005,
    0.01,
    0.025,
    0.05,
    0.1,
    0.25,
    0.5,
    1,
    2.5,
    5,
  ];

  final List<double> _bucketBounds;
  final Map<Labels, _HistState> _series = <Labels, _HistState>{};

  void observe(double value, [Labels? labels]) {
    final key = labels ?? Labels.empty;
    final s = _series.putIfAbsent(key, () => _HistState(_bucketBounds.length));
    s.sum += value;
    s.count += 1;
    for (var i = 0; i < _bucketBounds.length; i++) {
      if (value <= _bucketBounds[i]) s.buckets[i] += 1;
    }
  }

  @override
  void writeTo(StringBuffer out) {
    out
      ..writeln('# HELP $name $help')
      ..writeln('# TYPE $name histogram');
    if (_series.isEmpty) {
      // Emit a zero series so scrapers see the metric exists.
      for (final b in _bucketBounds) {
        out.writeln('${name}_bucket{le="${_fmt(b)}"} 0');
      }
      out
        ..writeln('${name}_bucket{le="+Inf"} 0')
        ..writeln('${name}_sum 0')
        ..writeln('${name}_count 0');
      return;
    }
    for (final e in _series.entries) {
      final base = e.key.canonical;
      final sep = base.isEmpty ? '' : '$base,';
      for (var i = 0; i < _bucketBounds.length; i++) {
        out.writeln(
          '${name}_bucket{${sep}le="${_fmt(_bucketBounds[i])}"} '
          '${_fmt(e.value.buckets[i].toDouble())}',
        );
      }
      out
        ..writeln(
          '${name}_bucket{${sep}le="+Inf"} ${_fmt(e.value.count.toDouble())}',
        )
        ..writeln(
          base.isEmpty
              ? '${name}_sum ${_fmt(e.value.sum)}'
              : '${name}_sum{$base} ${_fmt(e.value.sum)}',
        )
        ..writeln(
          base.isEmpty
              ? '${name}_count ${_fmt(e.value.count.toDouble())}'
              : '${name}_count{$base} ${_fmt(e.value.count.toDouble())}',
        );
    }
  }

  static List<double> _validateBuckets(List<double> bs) {
    if (bs.isEmpty) {
      throw ArgumentError.value(bs, 'buckets', 'must not be empty');
    }
    for (var i = 1; i < bs.length; i++) {
      if (!(bs[i] > bs[i - 1])) {
        throw ArgumentError.value(bs, 'buckets', 'must be strictly increasing');
      }
    }
    return List<double>.unmodifiable(bs);
  }
}

final class _HistState {
  _HistState(int n) : buckets = List<int>.filled(n, 0);
  final List<int> buckets;
  double sum = 0;
  int count = 0;
}

/// Registry of named metrics with a single exposition rendering.
final class MetricsRegistry {
  final Map<String, Metric> _metrics = <String, Metric>{};

  T register<T extends Metric>(T metric) {
    if (_metrics.containsKey(metric.name)) {
      throw StateError('metric ${metric.name} already registered');
    }
    _metrics[metric.name] = metric;
    return metric;
  }

  Metric? get(String name) => _metrics[name];

  Iterable<Metric> get all => _metrics.values;

  /// Render in Prometheus text exposition format (v0.0.4).
  String formatExposition() {
    final out = StringBuffer();
    for (final m in _metrics.values) {
      m.writeTo(out);
    }
    return out.toString();
  }
}

String _fmt(double v) {
  if (v.isNaN) return 'NaN';
  if (v == double.infinity) return '+Inf';
  if (v == double.negativeInfinity) return '-Inf';
  // Integer-valued doubles render without trailing `.0`.
  if (v == v.truncateToDouble() && v.abs() < 1e16) {
    return v.toInt().toString();
  }
  // `toString()` gives the shortest round-trip representation.
  return v.toString();
}
