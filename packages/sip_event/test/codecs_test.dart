import 'package:sip_event/sip_event.dart';
import 'package:test/test.dart';

void main() {
  group('EventHeader', () {
    test('parses plain package name', () {
      final h = EventHeader.parse('presence');
      expect(h.packageName, 'presence');
      expect(h.id, isNull);
      expect(h.params, isEmpty);
      expect(h.toString(), 'presence');
    });

    test('lower-cases package name', () {
      expect(EventHeader.parse('DiaLog').packageName, 'dialog');
    });

    test('parses id parameter', () {
      final h = EventHeader.parse('presence;id=abc123');
      expect(h.id, 'abc123');
      expect(h.toString(), 'presence;id=abc123');
    });

    test('passes other params through', () {
      final h = EventHeader.parse('reg;id=42;foo=bar;flag');
      expect(h.id, '42');
      expect(h.params['foo'], 'bar');
      expect(h.params.containsKey('flag'), isTrue);
      expect(h.params['flag'], isNull);
    });

    test('strips matching quotes on param values', () {
      final h = EventHeader.parse('presence;id="x.y"');
      expect(h.id, 'x.y');
    });

    test('rejects empty value', () {
      expect(() => EventHeader.parse(''), throwsFormatException);
    });

    test('rejects duplicate id', () {
      expect(
        () => EventHeader.parse('presence;id=a;id=b'),
        throwsFormatException,
      );
    });

    test('rejects empty id', () {
      expect(() => EventHeader.parse('presence;id='), throwsFormatException);
    });

    test('rejects illegal characters in event-type', () {
      expect(() => EventHeader.parse('bad header'), throwsFormatException);
    });

    test('accepts event-template separator', () {
      final h = EventHeader.parse('reg.summary');
      expect(h.packageName, 'reg.summary');
    });
  });

  group('SubscriptionStateHeader', () {
    test('parses active with expires', () {
      final h = SubscriptionStateHeader.parse('active;expires=600');
      expect(h.kind, SubscriptionStateKind.active);
      expect(h.expires, 600);
      expect(h.toString(), 'active;expires=600');
    });

    test('parses terminated with known reason', () {
      final h = SubscriptionStateHeader.parse('terminated;reason=timeout');
      expect(h.kind, SubscriptionStateKind.terminated);
      expect(h.reason, TerminationReason.timeout);
      expect(h.reasonRaw, 'timeout');
    });

    test('parses terminated with retry-after', () {
      final h = SubscriptionStateHeader.parse(
        'terminated;reason=probation;retry-after=120',
      );
      expect(h.reason, TerminationReason.probation);
      expect(h.retryAfter, 120);
    });

    test('preserves unknown reasons via reasonRaw', () {
      final h = SubscriptionStateHeader.parse('terminated;reason=banished');
      expect(h.reason, isNull);
      expect(h.reasonRaw, 'banished');
    });

    test('parses pending with extra params', () {
      final h = SubscriptionStateHeader.parse('pending;expires=30;custom=ok');
      expect(h.kind, SubscriptionStateKind.pending);
      expect(h.expires, 30);
      expect(h.params['custom'], 'ok');
    });

    test('rejects negative expires', () {
      expect(
        () => SubscriptionStateHeader.parse('active;expires=-1'),
        throwsFormatException,
      );
    });

    test('rejects empty reason', () {
      expect(
        () => SubscriptionStateHeader.parse('terminated;reason='),
        throwsFormatException,
      );
    });

    test('rejects unknown substate', () {
      expect(
        () => SubscriptionStateHeader.parse('frozen'),
        throwsFormatException,
      );
    });
  });

  group('EventPackageRegistry', () {
    test('register / lookup is case-insensitive', () {
      final reg = EventPackageRegistry()
        ..register(const StaticEventPackage(name: 'presence'));
      expect(reg.lookup('PRESENCE')?.name, 'presence');
      expect(reg.lookup('dialog'), isNull);
    });

    test('rejects duplicate registration', () {
      final reg = EventPackageRegistry()
        ..register(const StaticEventPackage(name: 'presence'));
      expect(
        () => reg.register(const StaticEventPackage(name: 'presence')),
        throwsStateError,
      );
    });
  });
}
