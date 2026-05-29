// InMemoryStore put/get throughput. The hot path for registrar
// lookups, pike alarm checks, dispatcher rotation state — anything
// in the request-handling loop that needs a keyed lookup.

import 'package:sip_store/sip_store.dart';

import '../../../tool/bench/harness.dart';

Future<void> main() async {
  final store = InMemoryStore<String, String>(sweepInterval: Duration.zero);
  // Pre-populate so `get` exercises the hit path.
  for (var i = 0; i < 1000; i++) {
    await store.put('k$i', 'v$i');
  }
  var i = 0;
  Bench.run('sip_store', 'InMemoryStore.get hit', () {
    store.get('k${i++ & 1023}');
  }, iterations: 50000);

  i = 0;
  Bench.run('sip_store', 'InMemoryStore.put overwrite', () {
    store.put('k${i++ & 1023}', 'v');
  }, iterations: 20000);

  await store.close();
}
