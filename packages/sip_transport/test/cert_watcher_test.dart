import 'dart:async';
import 'dart:io';

import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _fixtureDir = 'test/fixtures';

void main() {
  group('CertWatcher', () {
    late Directory tmp;
    late String certPath;
    late String keyPath;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('cert_watcher_');
      certPath = '${tmp.path}/server_cert.pem';
      keyPath = '${tmp.path}/server_key.pem';
      File('$_fixtureDir/server_cert.pem').copySync(certPath);
      File('$_fixtureDir/server_key.pem').copySync(keyPath);
    });

    tearDown(() async {
      await tmp.delete(recursive: true);
    });

    test('emits initial context and a fresh one when files change', () async {
      final watcher = CertWatcher(
        certPath: certPath,
        keyPath: keyPath,
        pollInterval: const Duration(milliseconds: 50),
        debounce: const Duration(milliseconds: 100),
      );
      final events = <SecurityContext>[];
      final sub = watcher.updates.listen(events.add);
      addTearDown(() async {
        await sub.cancel();
        await watcher.close();
      });

      final initial = await watcher.start();
      expect(initial, isA<SecurityContext>());

      // Wait for the initial event to land on the stream.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(events, hasLength(1));

      // Touch the cert file to bump its mtime (FAT-style filesystems
      // round mtime to 2s — write a tiny suffix to be safe).
      final original = File(certPath).readAsBytesSync();
      File(certPath).writeAsBytesSync([...original, 0x0a]);

      // Poll interval (50ms) + debounce (100ms) + margin.
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(
        events.length,
        greaterThanOrEqualTo(2),
        reason: 'expected a second context after cert mtime bump',
      );
    });

    test('close() stops the poll loop and closes streams', () async {
      final watcher = CertWatcher(
        certPath: certPath,
        keyPath: keyPath,
        pollInterval: const Duration(milliseconds: 50),
      );
      await watcher.start();
      await watcher.close();
      expect(watcher.updates, emitsDone);
    });
  });
}
