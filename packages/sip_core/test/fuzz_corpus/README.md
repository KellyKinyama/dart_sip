# Fuzz crash corpus

Every `*.sip` byte sequence in this directory was persisted by
`tool/fuzz.dart` after the parser threw something other than
`SipParseError` on that input. Each one therefore becomes a
permanent regression test, replayed by
`test/fuzz_corpus_regression_test.dart`.

## Workflow

1. Run the long-running driver:
   ```
   cd packages/sip_core
   dart run tool/fuzz.dart --minutes 30
   ```
2. On crash, the driver writes `crash_<fnv1a>.sip` (raw bytes) and
   `crash_<fnv1a>.txt` (mutator name, seed, iteration, exception,
   stack trace) into this directory.
3. Fix the parser bug.
4. `dart test --tags fuzz test/fuzz_corpus_regression_test.dart`
   confirms the crash no longer reproduces.
5. Keep the `.sip` file (and the sidecar) checked in.

## Reproducing a specific crash

The seed + iteration in the sidecar `.txt` reproduces the exact
input deterministically:

```
dart run tool/fuzz.dart --seed 0x5151babe --iterations <N+1>
```

(The driver replays iterations `[0..N]` with the same RNG sequence,
so the same iteration index always produces the same bytes for a
given seed.)
