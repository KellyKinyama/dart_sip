# dart_sip Roadmap

Guiding rule: **no feature ships without a deterministic test, a property
or fuzz pass, and (where applicable) an interop test against a real
implementation.** If the tests don't exist, the phase isn't done.

Status legend: `[ ]` not started · `[~]` in progress · `[x]` complete.

---

## Part A — Testing rails (the king)

These come first. Feature phases ride on them.

- [x] **T1. Test taxonomy + CI gate**
  - Tag every test: `unit`, `fsm-property`, `fuzz`, `loopback`, `interop`,
    `soak`, `perf`. _Done: per-package `dart_test.yaml` declares all
    seven; existing fuzz / FSM-property / loopback tests tagged._
  - `melos run test:unit` < 30 s. `melos run test:full` runs everything.
    _Done: `test:unit` / `test:fuzz` / `test:loopback` / `test:property`
    / `test:interop` / `test:full` / `test:soak` / `test:perf` scripts._
  - GitHub Actions matrix: Dart stable + beta × Linux + Windows.
    _Done: `.github/workflows/ci.yml` (static + unit + loopback +
    fuzz/property jobs) and `nightly.yml` (rotating fuzz seeds + soak
    placeholder)._
  - Coverage gate per core package: ≥ 90 % line on `sip_core`,
    `sip_transaction`, `sip_proxy`, `sip_dialog`. _Deferred: wire up
    `coverage:test_with_coverage` + threshold check after T2._

- [~] **T2. Golden-wire corpus**
  - `test/golden/` raw `.sip` byte fixtures across every method, plus
    malformed-but-tolerated cases. _Grown: 48 fixtures in
    `packages/sip_proxy/test/golden/` covering:
    methods (REGISTER ×3 incl. Path / Contact-expires param,
    INVITE ×7 incl. compact-form headers, multi-Via proxy chain,
    audio+video SDP, hold/sendonly, preloaded Route, Replaces,
    P-Asserted-Identity + Privacy, long User-Agent),
    OPTIONS ×2 (full + Max-Forwards:0 keepalive),
    CANCEL, MESSAGE (text/plain), SUBSCRIBE/NOTIFY/PUBLISH (presence
    + PIDF body), INFO (DTMF relay), PRACK (RAck), UPDATE
    (Session-Expires), REFER, ACK (2xx + non-2xx in-tx), BYE ×2
    (basic + in-dialog with Route);
    responses (100/180/183 with 100rel+RSeq, 200 to
    INVITE / REGISTER / OPTIONS / BYE / INVITE with Record-Route,
    202 to NOTIFY, 302 Moved Temporarily with q-valued Contacts,
    401 + WWW-Authenticate digest, 407 + Proxy-Authenticate digest,
    404, 408, 481, 486, 487, 488 + Warning, 491, 503 + Retry-After,
    603)._
  - Parser round-trip: parse → re-serialize → parse → byte- or
    semantically-equal. _Done:
    `packages/sip_proxy/test/golden_roundtrip_test.dart` auto-discovers
    every `*.sip` fixture and asserts structural equality (start line,
    ordered (name, trimmed-value) header list, body bytes). All 48
    fixtures green._
  - ≥ 200 goldens. _Open: 48 / 200. Remaining work: SDP edge cases
    (IPv6 connection, Opus, telephone-event, BUNDLE), TCP/TLS/WSS
    Via variants, malformed-but-tolerated cases (extra whitespace,
    trailing semicolons), real-world captures from pjsip / baresip /
    Linphone / FreeSWITCH / Kamailio._

- [~] **T3. Property-test framework**
  - Generators for `SipUri`, `SipMessage`, route sets, Via stacks,
    dialog IDs, transaction keys. _Done for `SipUri`, INVITE wire
    spec, Via branches, and request specs (see
    `packages/sip_core/test/property_test.dart` and
    `packages/sip_transaction/test/transaction_key_property_test.dart`)._
  - Properties: parser totality, Via-branch uniqueness, CSeq
    monotonicity, dialog-ID symmetry, transaction-key collision
    freedom, proxy idempotence under retransmit. _9 properties shipped:
    P1 CSeq toString/parse round-trip, P2 parser canonicalises header
    names regardless of wire case, P3 `SipUri` toString/parse
    round-trip, P4 INVITE wire round-trip preserves header tuples +
    body, P5 parsed `bodyLength` matches declared `Content-Length`,
    P6 random-branch generator is collision-free over 1000 draws,
    K1 `TransactionKey.forRequest` deterministic on identical bytes,
    K2 distinct (branch, sent-by, method) tuples yield distinct keys,
    K3 ACK collapses to the INVITE server-tx key (RFC §17.2.3). All
    run at 1000 cases each with deterministic seeds. Parser totality
    is already covered by `parser_fuzz_test.dart` (2000 iter × 3
    mutators). Open: dialog-ID symmetry and proxy-idempotence
    properties land with the dialog/proxy work._
  - 8+ named properties, ≥ 1000 cases each, shrinking on failure.
    _Done: 9 named properties × 1000 cases. Shrinking still hand-
    rolled (each failure prints its case# + seed); a `package:glados`
    integration is tracked for later._

- [ ] **T4. Fuzz expansion + corpus minimization**
  - Long-running mode `dart run tool/fuzz.dart --minutes 30`.
  - Structured-aware mutators (header-grammar, SDP).
  - Crash corpus in `test/fuzz_corpus/`; nightly ≥ 1 M iterations.

- [~] **T5. Deterministic virtual-network harness (`sip_testnet`)**
  - In-memory `SipTransport` with loss / dup / latency / MTU knobs,
    driven by `FakeScheduler`. _Done: `packages/sip_testnet/` ships
    `VirtualNetwork`, `VirtualSipTransport`, `NetworkPolicy`, and a
    shipped `FakeScheduler`. Per-(src,dst) send/delivered/dropped
    counters. 11 tests pin: ideal delivery, loss=1 / loss=0.5
    determinism, latency-driven scheduling, latency-window reorder,
    zero-jitter FIFO, dup=1, MTU drop, black-hole, parse-error
    surfacing, double-bind detection._
  - Integration proof: full `TransactionManager` (real RFC 3261 §17
    INVITE FSM with Timer A/B) drives an INVITE through the virtual
    network to an echo-UAS and back. 3 tests pin zero-loss success,
    `loss=0.3` recovery via Timer A retransmissions, and `loss=1.0`
    leading to `TransactionTimeoutEvent` (Timer B). _Note: `_settle`
    helper interleaves `scheduler.advance(Duration.zero)` with
    microtask flushes because broadcast `incoming` listeners deliver
    asynchronously._
  - Every transaction/proxy/dialog/B2BUA test re-runs under
    `LossyNetwork(loss: 0.2, reorder: 0.1)`. _Open: parametrised
    harness + per-package re-run job._

- [ ] **T6. Conformance suites against real stacks**
  - sipp scenarios in `test/interop/sipp/` (UAC/UAS/registrar/proxy).
  - pjsua end-to-end headless.
  - docker-compose interop: dart_sip vs Kamailio / Asterisk /
    FreeSWITCH / Janus.

- [ ] **T7. Perf + soak benchmarks with regression gates**
  - `benchmark/` per package; JSON results; PR-vs-`main` diff;
    fail PR on > 10 % regression.
  - Nightly 24 h soak at 1 k cps under lossy network, assert table
    sizes return to zero.

- [~] **T8. Static analysis maxed + architecture test**
  - `analysis_options.yaml` already strict; add custom lints (no
    `print`, no raw `DateTime.now`, no raw `Timer`). _Open: package
    `custom_lint`-based rules._
  - `test/architecture_test.dart` scans imports and enforces:
    `sip_core` may not import `dart:io`; `sip_proxy` may not import
    `sip_uas`; etc. _Done: `packages/sip_testnet/test/architecture_test.dart`
    enforces 8 rules: R1 sip_core io-free, R2 sip_core timing-free,
    R3 sip_core depends on no other sip_* package, R4 no `print(`
    in any `lib/`, R5 no `../../` cross-package relative imports,
    R6 tests don't reach into another package's `src/`, R7 every
    sip_* has pubspec + matching public library file, plus a
    discovery test pinning the 12-package count. All 8 green._

- [ ] **T9. Mutation testing**
  - Monthly `mutation_test` on `sip_core`, `sip_transaction`.
  - Mutation score ≥ 75 %; survivors become test-debt issues.

- [ ] **T10. Spec traceability matrix**
  - `// @rfc 3261 §17.1.1.2` annotations; scanner generates
    `docs/rfc_matrix.md`; "untraced clause" lint fails build.

---

## Part B — Feature phases (operator-value order)

- [ ] **P22. Routing / config layer (`sip_route`)** — declarative
  routing DSL, hot reload, pseudo-variable expansion. Single biggest
  gap to Kamailio.
- [ ] **P23. Persistence + replication (`sip_store`)** —
  `Store<K,V>` with in-memory / SQLite / Postgres / Redis backends;
  Jepsen-lite tests.
- [ ] **P24. Rate-limit + abuse control (`sip_guard`)** — `pike` +
  `pipelimit` + `secfilter` equivalent.
- [ ] **P25. NAT + media-relay control (`sip_media`)** — rtpengine
  NG client; nathelper-style rport/Contact rewrite; ICE-lite.
- [ ] **P26. Observability (`sip_obs`)** — HEP3, structured JSON
  logs, Prometheus metrics, OpenTelemetry traces.
- [ ] **P27. Control plane (`sip_rpc` + `dartsipctl`)** — JSON-RPC
  over unix socket + HTTP; CLI tool.
- [ ] **P28. Dispatcher / load balancer (`sip_dispatch`)** —
  weighted destinations, OPTIONS health probes, sticky-by-Call-ID.
- [ ] **P29. Topology hiding (`topoh` analog)** — encrypted Via /
  Record-Route, key rotation.
- [ ] **P30. Multi-isolate transport fan-out** — N receive isolates,
  consistent-hash by source; perf gate ≥ 4× single-isolate.
- [ ] **P31. STIR/SHAKEN (RFC 8224)** — Identity sign/verify, JWKS.
- [ ] **P32. Presence / messaging slice** — SUBSCRIBE/NOTIFY,
  MESSAGE, presence event package.
- [ ] **P33. SCTP transport.**
- [ ] **P34. Outbound + GRUU (RFC 5626 / 5627).**
- [ ] **P35. Packaging + distribution** — `dart compile exe`,
  Dockerfile, deb/rpm via nfpm, systemd, Helm chart.
- [ ] **P36+. IMS / Diameter / SCA / MSRP / XCAP** — deferred until
  a concrete user appears.

---

## Sequencing

1. Now: T1 → T2 → T5 (rails first).
2. Then: T6–T8 parallel with **P22 (routing)** and **P23 (persistence)**.
3. Then: P24 → P25 → P26 → P27 (the operator quartet).
4. Then: P28–P31 (hardening). T9, T10, P32–P35 ride alongside.

## Definition of "stands against Kamailio for 80 % of deployments"

Stateful proxy + registrar in front of `rtpengine`, persistent
location service, rate limiting, HEP capture, Prometheus metrics,
hot-reloadable routing script, 24 h soak at 500 cps with zero leaks —
all proven by CI, not by demo. That is **T1–T8 + P22 + P23 + P24 +
P25 + P26 + P27 + P30**. Everything beyond is specialization.
