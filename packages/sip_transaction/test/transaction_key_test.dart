import 'package:sip_core/sip_core.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

const _parser = SipParser();

void main() {
  group('TransactionKey', () {
    test('forRequest builds key from a compliant INVITE', () {
      final req =
          _parser.parse(
                wire(
                  buildInviteWire(
                    branch: 'z9hG4bK-abc',
                    fromHost: '203.0.113.5',
                    fromPort: 5060,
                  ),
                ),
              )
              as SipRequest;
      final key = TransactionKey.forRequest(req);
      expect(key, isNotNull);
      expect(key!.branch, 'z9hG4bK-abc');
      expect(key.sentByHost, '203.0.113.5');
      expect(key.sentByPort, 5060);
      expect(key.method, 'INVITE');
    });

    test('forRequest returns null for legacy non-z9hG4bK branch', () {
      final w = buildInviteWire().replaceFirst(
        'branch=z9hG4bKtest1',
        'branch=legacy123',
      );
      final req = _parser.parse(wire(w)) as SipRequest;
      expect(TransactionKey.forRequest(req), isNull);
    });

    test('ACK key maps to INVITE so it matches the INVITE server tx', () {
      // Build an ACK with same branch as an INVITE.
      const ack =
          'ACK sip:bob@x SIP/2.0\r\n'
          'Via: SIP/2.0/UDP 1.2.3.4:5060;branch=z9hG4bK-shared\r\n'
          'Max-Forwards: 70\r\n'
          'To: <sip:bob@x>;tag=bob\r\n'
          'From: <sip:a@x>;tag=al\r\n'
          'Call-ID: c1\r\n'
          'CSeq: 1 ACK\r\n'
          'Content-Length: 0\r\n\r\n';
      final req = _parser.parse(wire(ack)) as SipRequest;
      final key = TransactionKey.forRequest(req);
      expect(key, isNotNull);
      expect(
        key!.method,
        'INVITE',
        reason: 'ACK keys must collapse to INVITE per §17.2.3',
      );
    });

    test('TransactionKey equality + hashCode constructors', () {
      const a = TransactionKey(
        branch: 'z9hG4bK1',
        sentByHost: 'h',
        sentByPort: 5060,
        method: 'INVITE',
      );
      const b = TransactionKey(
        branch: 'z9hG4bK1',
        sentByHost: 'h',
        sentByPort: 5060,
        method: 'INVITE',
      );
      const c = TransactionKey(
        branch: 'z9hG4bK1',
        sentByHost: 'h',
        sentByPort: 5060,
        method: 'BYE',
      );
      expect(a, equals(b));
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(equals(c)));
    });
  });
}
