import 'package:sip_obs/sip_obs.dart';
import 'package:test/test.dart';

void main() {
  group('Counter', () {
    test('inc accumulates per label set', () {
      final c = Counter(name: 'requests_total', help: 'Requests');
      c.inc();
      c.inc(null, 2);
      expect(c.value(), 3);
    });

    test('rejects negative delta', () {
      final c = Counter(name: 'x', help: 'h');
      expect(() => c.inc(null, -1), throwsArgumentError);
    });

    test('label sets are isolated', () {
      final c = Counter(
        name: 'sip_messages_total',
        help: 'h',
        labelNames: ['method'],
      );
      c.inc(Labels({'method': 'INVITE'}));
      c.inc(Labels({'method': 'INVITE'}));
      c.inc(Labels({'method': 'BYE'}));
      expect(c.value(Labels({'method': 'INVITE'})), 2);
      expect(c.value(Labels({'method': 'BYE'})), 1);
    });

    test('exposition includes HELP/TYPE and sorted labels', () {
      final c = Counter(
        name: 'sip_requests_total',
        help: 'SIP requests',
        labelNames: ['method'],
      );
      c.inc(Labels({'method': 'INVITE'}));
      final out = c._render();
      expect(out, contains('# HELP sip_requests_total SIP requests'));
      expect(out, contains('# TYPE sip_requests_total counter'));
      expect(out, contains('sip_requests_total{method="INVITE"} 1'));
    });
  });

  group('Gauge', () {
    test('set/inc/dec all work', () {
      final g = Gauge(name: 'active', help: 'h');
      g.set(5);
      g.inc();
      g.dec(null, 2);
      expect(g.value(), 4);
    });
  });

  group('Histogram', () {
    test('observe puts values in the right cumulative buckets', () {
      final h = Histogram(
        name: 'lat_seconds',
        help: 'latency',
        buckets: const [0.01, 0.1, 1.0],
      );
      h.observe(0.005); // hits all three buckets
      h.observe(0.05); // hits .1 and 1
      h.observe(2.0); // hits no bucket but +Inf
      final out = h._render();
      expect(out, contains('lat_seconds_bucket{le="0.01"} 1'));
      expect(out, contains('lat_seconds_bucket{le="0.1"} 2'));
      expect(out, contains('lat_seconds_bucket{le="1"} 2'));
      expect(out, contains('lat_seconds_bucket{le="+Inf"} 3'));
      expect(out, contains('lat_seconds_count 3'));
    });

    test('rejects non-increasing buckets', () {
      expect(
        () => Histogram(name: 'x', help: 'h', buckets: const [1.0, 0.5]),
        throwsArgumentError,
      );
    });
  });

  group('MetricsRegistry.formatExposition', () {
    test('renders all registered metrics', () {
      final r = MetricsRegistry()
        ..register(Counter(name: 'a_total', help: 'A'))
        ..register(Gauge(name: 'b', help: 'B'));
      final text = r.formatExposition();
      expect(text, contains('# TYPE a_total counter'));
      expect(text, contains('# TYPE b gauge'));
    });

    test('refuses duplicate names', () {
      final r = MetricsRegistry()
        ..register(Counter(name: 'a_total', help: 'A'));
      expect(
        () => r.register(Counter(name: 'a_total', help: 'B')),
        throwsStateError,
      );
    });
  });

  group('label escaping', () {
    test('escapes quotes, backslashes, and newlines', () {
      final c = Counter(name: 'evt_total', help: 'h', labelNames: ['v']);
      c.inc(Labels({'v': 'a"b\\c\nd'}));
      final out = c._render();
      expect(out, contains(r'evt_total{v="a\"b\\c\nd"} 1'));
    });

    test('rejects bad metric names', () {
      expect(() => Counter(name: '1bad', help: 'h'), throwsArgumentError);
    });
  });
}

extension on Metric {
  String _render() {
    final sb = StringBuffer();
    writeTo(sb);
    return sb.toString();
  }
}
