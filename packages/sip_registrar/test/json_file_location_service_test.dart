import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

Binding _binding({
  required String aor,
  required String contactUri,
  required String callId,
  required int cseq,
  required DateTime expiresAt,
  double? q,
}) {
  final uri = SipUri.parse(contactUri);
  return Binding(
    aor: aor,
    contactUriKey: canonicalContactKey(uri),
    contact: NameAddr(uri: uri, hasAngleBrackets: true),
    callId: callId,
    cseq: cseq,
    expiresAt: expiresAt,
    q: q,
  );
}

void main() {
  group('JsonFileLocationService', () {
    late Directory tmp;
    late File store;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('json-loc-svc-');
      store = File('${tmp.path}/bindings.json');
    });

    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('open on missing file yields an empty store', () async {
      final svc = await JsonFileLocationService.open(store);
      expect(svc.totalBindings, 0);
      expect(await svc.get('sip:alice@example.com'), isEmpty);
    });

    test('the binding source flow persists across re-open', () async {
      final svc = await JsonFileLocationService.open(store);
      final source = Endpoint(
        address: InternetAddress('192.0.2.10'),
        port: 49152,
        protocol: TransportProtocol.wss,
      );
      await svc.upsert(
        _binding(
          aor: 'sip:alice@example.com',
          contactUri: 'sip:alice@abc.invalid;transport=ws',
          callId: 'cid-src',
          cseq: 1,
          expiresAt: DateTime.utc(2026, 5, 28, 13),
        ).copyWith(source: source),
      );

      final reopened = await JsonFileLocationService.open(store);
      final b = (await reopened.get('sip:alice@example.com')).single;
      expect(b.source, source);
    });

    test('upsert persists across re-open', () async {
      final svc = await JsonFileLocationService.open(store);
      final now = DateTime.utc(2026, 5, 28, 12);
      await svc.upsert(_binding(
        aor: 'sip:alice@example.com',
        contactUri: 'sip:alice@192.0.2.10:5060',
        callId: 'cid-1',
        cseq: 1,
        expiresAt: now.add(const Duration(seconds: 3600)),
        q: 0.5,
      ));
      await svc.upsert(_binding(
        aor: 'sip:alice@example.com',
        contactUri: 'sip:alice@192.0.2.11:5060',
        callId: 'cid-1',
        cseq: 2,
        expiresAt: now.add(const Duration(seconds: 3600)),
      ));
      expect(svc.totalBindings, 2);
      expect(await store.exists(), isTrue);

      final reopened = await JsonFileLocationService.open(store);
      expect(reopened.totalBindings, 2);
      final bindings = await reopened.get('sip:alice@example.com');
      expect(bindings, hasLength(2));
      final first = bindings.firstWhere((b) => b.q == 0.5);
      expect(first.contactUriKey, contains('192.0.2.10'));
      expect(first.cseq, 1);
      expect(first.callId, 'cid-1');
      expect(
        first.expiresAt.toUtc(),
        now.add(const Duration(seconds: 3600)),
      );
    });

    test('upsert replaces by contactUriKey', () async {
      final svc = await JsonFileLocationService.open(store);
      final now = DateTime.utc(2026, 5, 28, 12);
      await svc.upsert(_binding(
        aor: 'sip:alice@example.com',
        contactUri: 'sip:alice@192.0.2.10:5060',
        callId: 'cid-1',
        cseq: 1,
        expiresAt: now.add(const Duration(seconds: 3600)),
      ));
      // Same URI key (host+port+user collide), new CSeq.
      await svc.upsert(_binding(
        aor: 'sip:alice@example.com',
        contactUri: 'sip:alice@192.0.2.10:5060;transport=tcp',
        callId: 'cid-1',
        cseq: 2,
        expiresAt: now.add(const Duration(seconds: 7200)),
      ));
      expect(svc.totalBindings, 1);
      final bindings =
          await (await JsonFileLocationService.open(store)).get(
        'sip:alice@example.com',
      );
      expect(bindings.single.cseq, 2);
    });

    test('remove and removeAll persist', () async {
      final svc = await JsonFileLocationService.open(store);
      final now = DateTime.utc(2026, 5, 28, 12);
      await svc.upsert(_binding(
        aor: 'sip:alice@example.com',
        contactUri: 'sip:alice@192.0.2.10:5060',
        callId: 'cid-1',
        cseq: 1,
        expiresAt: now.add(const Duration(seconds: 3600)),
      ));
      await svc.upsert(_binding(
        aor: 'sip:bob@example.com',
        contactUri: 'sip:bob@192.0.2.20:5060',
        callId: 'cid-2',
        cseq: 1,
        expiresAt: now.add(const Duration(seconds: 3600)),
      ));

      final removed = await svc.remove(
        'sip:alice@example.com',
        canonicalContactKey(SipUri.parse('sip:alice@192.0.2.10:5060')),
      );
      expect(removed, isTrue);

      await svc.removeAll('sip:bob@example.com');

      final reopened = await JsonFileLocationService.open(store);
      expect(reopened.totalBindings, 0);
    });

    test('sweep drops expired bindings and persists', () async {
      final svc = await JsonFileLocationService.open(store);
      final now = DateTime.utc(2026, 5, 28, 12);
      await svc.upsert(_binding(
        aor: 'sip:alice@example.com',
        contactUri: 'sip:alice@192.0.2.10:5060',
        callId: 'cid-1',
        cseq: 1,
        expiresAt: now.subtract(const Duration(seconds: 5)),
      ));
      await svc.upsert(_binding(
        aor: 'sip:alice@example.com',
        contactUri: 'sip:alice@192.0.2.11:5060',
        callId: 'cid-1',
        cseq: 2,
        expiresAt: now.add(const Duration(seconds: 3600)),
      ));
      await svc.sweep(now);
      expect(svc.totalBindings, 1);
      final reopened = await JsonFileLocationService.open(store);
      expect(reopened.totalBindings, 1);
      expect(
        (await reopened.get('sip:alice@example.com')).single.contactUriKey,
        contains('192.0.2.11'),
      );
    });

    test('corrupt JSON throws on open', () async {
      await store.writeAsString('not valid json {');
      await expectLater(
        JsonFileLocationService.open(store),
        throwsA(isA<FormatException>()),
      );
    });
  });
}
