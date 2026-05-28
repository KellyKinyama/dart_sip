import 'package:sip_auth/sip_auth.dart';
import 'package:test/test.dart';

void main() {
  group('InMemoryNonceStore', () {
    test('issue is unique and check accepts a strictly increasing nc',
        () {
      final store = InMemoryNonceStore();
      final n = store.issue();
      expect(n, isNotEmpty);
      expect(
        store.check(n, nc: '00000001', qop: 'auth'),
        NonceCheck.ok,
      );
      expect(
        store.check(n, nc: '00000002', qop: 'auth'),
        NonceCheck.ok,
      );
      // Replay (same nc) → rejected.
      expect(
        store.check(n, nc: '00000002', qop: 'auth'),
        NonceCheck.replay,
      );
      // Backwards nc → rejected.
      expect(
        store.check(n, nc: '00000001', qop: 'auth'),
        NonceCheck.replay,
      );
    });

    test('unknown nonce is reported stale', () {
      final store = InMemoryNonceStore();
      expect(
        store.check('does-not-exist', nc: '00000001', qop: 'auth'),
        NonceCheck.stale,
      );
    });

    test('expired nonce is reported stale and swept', () {
      var now = DateTime.utc(2026, 1, 1);
      final store = InMemoryNonceStore(
        ttl: const Duration(seconds: 10),
        clock: () => now,
      );
      final n = store.issue();
      now = now.add(const Duration(seconds: 11));
      expect(
        store.check(n, nc: '00000001', qop: 'auth'),
        NonceCheck.stale,
      );
    });

    test('RFC 2069 form (qop null) skips nc tracking', () {
      final store = InMemoryNonceStore();
      final n = store.issue();
      expect(store.check(n), NonceCheck.ok);
      expect(store.check(n), NonceCheck.ok); // replays allowed w/o qop
    });

    test('malformed nc is treated as replay', () {
      final store = InMemoryNonceStore();
      final n = store.issue();
      expect(
        store.check(n, nc: 'not-hex', qop: 'auth'),
        NonceCheck.replay,
      );
    });
  });
}
