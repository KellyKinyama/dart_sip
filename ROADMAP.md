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

- [~] **T4. Fuzz expansion + corpus minimization**
  - Long-running mode `dart run tool/fuzz.dart --minutes 30`.
    _Done: `packages/sip_core/tool/fuzz.dart` accepts
    `--minutes N | --iterations N`, `--seed 0xN`, `--corpus DIR`.
    Reports rolling iter/sec, OK / parseErr / crash counts. SIGINT
    prints a final summary. Measured throughput ~11k iter/s on
    Windows/Dart-stable → a 30-minute run yields ~20M iterations,
    comfortably over the ≥ 1M target._
  - Structured-aware mutators (header-grammar, SDP).
    _Done: 33 named mutators in
    `packages/sip_core/tool/structured_mutators.dart`. Header
    grammar: missing colon, empty name, whitespace / non-ASCII in
    name, null byte / embedded CR in value, very long value,
    2000-header pile, conflicting / negative / huge Content-Length,
    bare-LF terminators, folded continuation, missing final CRLF,
    mutilated status line, malformed request line, bad CSeq method,
    empty Via branch, malformed Request-URI. SDP grammar: removed
    `v=0`, numeric / alpha bad port, 256× duplicate `m=`, 2000× `a=`
    attributes, 16 KB fmtp, truncated `c=`, bit-flip, empty
    attribute, embedded binary garbage, Content-Length
    under-/overstated. CI smoke run:
    `packages/sip_core/test/fuzz_structured_test.dart` exercises
    every mutator × 200 iterations (6 600 cases) with deterministic
    seeds — all green._
  - Crash corpus in `test/fuzz_corpus/`; nightly ≥ 1M iterations.
    _Done: driver writes `crash_<fnv1a16>.sip` + sidecar `.txt`
    (mutator / seed / iteration / exception / stack) on any non-
    `SipParseError` throw.
    `packages/sip_core/test/fuzz_corpus_regression_test.dart`
    auto-replays every persisted `*.sip` through the parser so
    fixed bugs stay fixed. Directory README documents the workflow.
    Corpus currently empty: 20 000-iteration smoke run found zero
    parser bugs. Open: a nightly GitHub Actions job that runs
    `dart run tool/fuzz.dart --minutes 90` with a rotating seed
    and uploads any new `crash_*.sip` as an artifact._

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

- [ ] **T6. Conformance suites against real stacks** — staged in
  legs so feature phases pick up an interop scenario as they land,
  not as a big-bang at the end. _Legs:_ (1) `test/interop/sipp/`
  scaffold + a `dart run tool/interop.dart --target sipp
  --scenario NAME` wrapper that boots dart_sip, runs sipp from a
  pinned container, and asserts on exit code + call count; (2)
  `test/interop/compose/` docker-compose with services for
  Kamailio (stock 5.8 cfg), Asterisk, FreeSWITCH, Janus, plus
  dart_sip as proxy and as registrar; nightly GH Actions
  `interop.yml` (per-PR is too slow); (3) one canonical scenario
  per peer (Kamailio→dart_sip→Kamailio transit; Asterisk REGISTER
  + INVITE through dart_sip; FreeSWITCH B-leg; Janus WebRTC
  through dart_sip + rtpengine \[needs P25/P31\]; pjsua REGISTER
  with digest \[needs P37\]); (4) every interop run uploads a HEP
  pcap as an artifact and any new failure is reduced into a T2
  golden.

- [ ] **T7. Perf + soak benchmarks with regression gates** —
  sequenced after P26 because "table sizes returned to zero" needs
  Prometheus to assert against. _Leg 1 (per-package micro-bench
  spine)_: shipped. `tool/bench/harness.dart` exposes
  `Bench.run(package, name, body, {iterations, warmup})` that
  records `{package, name, iterations, elapsedMicros, nsPerOp,
  opsPerSecond}` and emits the full result array as JSON on
  stdout. `tool/bench/run_all.dart` discovers every
  `packages/*/benchmark/*_bench.dart`, runs each in its own `dart`
  process (so allocation budgets don't bleed across benches),
  collects the JSON arrays and writes a combined
  `benchmark-results.json`; non-JSON-emitting benches are skipped
  with a warning so legacy `package:benchmark_harness` reports
  stay usable for humans. `tool/bench/diff.dart BASELINE CURRENT
  [--threshold 0.10]` keys on `${package}::${name}`, exits 1 on
  any `nsPerOp` regression beyond the threshold (default 10 %),
  and prints NEW / REMOVED / IMPROVE / ok / REGRESS rows.
  Wired into melos as `bench:run` and `bench:diff`. Seeded with
  three benchmarks: `sip_core/benchmark/parse_bench.dart`
  (`SipParser.parse INVITE+SDP` and `parse + Via/From/To/CSeq/
  Contact`), `sip_transaction/benchmark/transaction_key_bench.dart`
  (`TransactionKey.forRequest INVITE`), and
  `sip_store/benchmark/in_memory_store_bench.dart`
  (`InMemoryStore.get hit` and `InMemoryStore.put overwrite`).
  CI wiring (run `bench:run` on `main` into `bench-baseline.json`,
  on the PR head into `bench-current.json`, then `bench:diff`) is
  the remaining piece of leg 1. _Remaining legs:_ (2) macro perf
  bench — sipp INVITE-rate ramp against dart_sip proxy +
  registrar on a pinned runner; targets **1 000 cps sustained on
  4 vCPU**, with "within 3× of Kamailio per core" as the parity
  claim (real ratio measured once the bench exists); (3)
  `tool/soak.dart` boots dart_sip behind a lossy `sip_testnet`
  and drives sipp at 500 cps for 24 h, polls Prometheus every 60
  s, asserts at end-of-run that with traffic stopped the
  transaction + dialog tables drain to 0, RSS is within 10 % of
  the t=1 h baseline, and zero unexpected WARN+ log lines fired;
  (4) self-hosted-runner `soak.yml` runs the 24 h harness nightly
  (GH-hosted runners refuse it) and uploads the Prometheus
  snapshot + HEP pcap; (5) `package:vm_service`-backed
  allocation-budget tests pin per-operation allocation counts on
  hot paths (parser step, FSM step) so regressions are caught at
  PR time without waiting on a 24 h soak.

- [~] **T8. Static analysis maxed + architecture test**
  - `analysis_options.yaml` already strict; add custom lints (no
    `print`, no raw `DateTime.now`, no raw `Timer`). _Shipped as
    ratchet rules in `packages/sip_testnet/test/architecture_test.dart`
    (R4 `print(`, R8 `DateTime.now(`, R9 `Timer(` / `Timer.periodic(`)
    rather than as a `custom_lint` package — keeps the rule set in
    one file, zero external deps, and makes waivers explicit
    (every allowlist entry is reviewed in the same PR that adds it).
    The ratchet asserts both directions: new offenders fail, and
    stale allowlist entries whose hit no longer exists also fail,
    so the list cannot rot. **Open follow-up:** convert the
    allowlists to fix-it issues so the residuals (b2bua wall-clock
    log timestamp, route engine swap timestamp, journaled_store
    TTL math, stream-transport keep-alive) migrate to injected
    `Clock` / `Scheduler`._
  - `test/architecture_test.dart` scans imports and enforces:
    `sip_core` may not import `dart:io`; `sip_proxy` may not import
    `sip_uas`; etc. _Done: `packages/sip_testnet/test/architecture_test.dart`
    enforces 9 rules: R1 sip_core io-free, R2 sip_core timing-free,
    R3 sip_core depends on no other sip_* package, R4 no `print(`
    in any `lib/`, R5 no `../../` cross-package relative imports,
    R6 tests don't reach into another package's `src/`, R7 every
    sip_* has pubspec + matching public library file, R8 ratchet
    on raw `DateTime.now()` in lib/, R9 ratchet on raw `Timer(` /
    `Timer.periodic(` in lib/, plus a discovery test pinning the
    15-package count. All 10 green._

- [ ] **T9. Mutation testing**
  - Monthly `mutation_test` on `sip_core`, `sip_transaction`.
  - Mutation score ≥ 75 %; survivors become test-debt issues.

- [ ] **T10. Spec traceability matrix**
  - `// @rfc 3261 §17.1.1.2` annotations; scanner generates
    `docs/rfc_matrix.md`; "untraced clause" lint fails build.

---

## Part B — Feature phases (operator-value order)

- [x] **P22. Routing / config layer (`sip_route`)** — declarative
  routing DSL, hot reload, pseudo-variable expansion. Single biggest
  gap to Kamailio. _Legs 1–5 shipped. **Leg 1 (data model + evaluator)**:
  new `packages/sip_route/` package (13 packages total).
  `MessageContext` (lazy parses Request-URI, From, To, CSeq, Vias),
  `Template` (22 Kamailio-style pseudo-vars `$rm $ru $rU $rd $rp $fu
  $fU $fd $ft $tu $tU $td $tt $ci $cs $cm $mb $ml $si $sp $rt
  $hdr(NAME)` with `$$` escape; unknown vars rejected at parse time),
  sealed `Predicate` AST + `Pred` builder (always/never, method /
  methodIn, requestHost/User/Regex, fromDomain/toDomain, hasHeader/
  headerEquals, sourceAddress, pseudoVarEquals/pseudoVarMatches,
  and/or/not — `and([])` ≡ always, `or([])` ≡ never), templated
  action specs (`ForwardSpec`, `ReplySpec`, `DropSpec`,
  `SetHeaderSpec`, `RemoveHeaderSpec`) resolved into a literal-string
  action family at evaluation time, `Engine` with first-match-wins +
  `evaluateTraced` for diagnostics, pluggable extra
  `PseudoVarResolver` overrides. **Leg 2 (proxy adapter)**:
  `sip_proxy.RoutedRouter` translates engine output to wire-level
  `RoutingAction`s — applies SetHeader/RemoveHeader via
  `SipWireBuilder`, resolves Forward host/port/transport with literal
  fast-path + DNS, prepends Via and decrements Max-Forwards
  (RFC 3261 §16.6), short-circuits on Reply/Drop, enforces
  Max-Forwards = 0 → 483, falls back to inner `Router` (or 404) when
  the engine has no rule, delegates response handling to fallback.
  **Leg 3 (text DSL)**: `RouteScript.parse(String) → RuleSet` —
  Kamailio-flavoured surface (`when EXPR { stmts; } default { ... }`),
  operators `== != =~ && || !`, primaries `true/false/(...)/
  has_header(...)/source_address(...)`, statements `forward(host[,
  port[, transport]]); reply(code[, reason]); drop([reason]);
  set_header(name, value); remove_header(name)`, string literals with
  `\\ \" \n \r \t \$` escapes (unknown `\X` passed through so regex
  literals work), `$var` / `$var(arg)` interpolation, `#` line
  comments, parse errors with line/column. Tests: 21 unit pseudo-var
  + 11 template + 11 predicate + 7 engine + 16 DSL + 6 hot-reload
  + 6 property tests (1000 cases each) = 81 in `sip_route`; 11
  `RoutedRouter` adapter tests in `sip_proxy`. All green; workspace analyzer clean. **Leg 4 (hot reload)**: `EngineHolder`
  (mutable reference + `onSwap` broadcast stream + `EngineProvider`
  closure), `ScriptHotLoader.watch(path)` (parent-directory
  `FileSystemEntity` watcher with debounce; reload failures preserve
  the previous engine and surface on an `errors` stream of
  `ReloadError`), `ScriptHotLoader.manual(path)` + explicit
  `reloadNow()` for tests, `RoutedRouter.fromProvider(provider, ...)`
  resolves the engine on every call so swaps take effect on the next
  request. **Leg 5 (e2e loopback)**: `routed_router_e2e_test.dart`
  binds three loopback UDP transports (UAC → proxy → UAS), drives the
  proxy through a `ScriptHotLoader` + `RoutedRouter.fromProvider`,
  asserts that `set_header("X-Tenant", "gold"); forward(...)` from
  the script reaches the UAS with the rewrite and a stamped Via /
  decremented Max-Forwards, and that re-writing the script + calling
  `reloadNow()` flips a subsequent INVITE to `reply(403, ...)` on
  the live transport. 2 new tests in `sip_proxy` (tagged `loopback`).
  **Leg 6 (route blocks)**: top-level `route NAME { ... }` definitions
  + `route(NAME);` call statement, inlined at parse time with
  duplicate-name and cycle detection (direct and self-cycles rejected
  with a `ScriptError`). **Leg 7 (CIDR predicate)**: `CidrRange.parse`
  (IPv4 + IPv6, prefix-masked once), `Pred.sourceInCidr("10.0.0.0/8")`
  + DSL `source_in_cidr("...")` — malformed ranges surface as
  `ScriptError`, null sources evaluate false, cross-family is false.
  **Leg 8 (dispatcher / dst_set)**: `DispatcherGroup` (round-robin /
  random / call-id hash strategies, weighted endpoints), `DispatchSpec`
  resolves at evaluation time into a `ForwardAction`, DSL
  `dispatch(GROUP_ID);` looks up via `RouteScript.parse(..., dispatchers:
  ...)` — unknown IDs are parse errors. **Leg 9 (config bag)**:
  `ConfigBag` mutable key/value store + `changes` broadcast stream;
  `bag.engineExtraResolvers` plus `ConfigBag.scriptExtraVarNames` wire
  `$cfg(NAME)` through templates, so operator-tunable values (edge
  hosts, header overrides) update without re-parsing the script. After
  legs 6–9: 109 tests in `sip_route` (28 new across 4 files); workspace
  analyzer clean; `sip_proxy` regression suite (99) unchanged.
  Open (later legs):
  dialog-aware routing, weighted-OPTIONS health probes for dispatcher
  groups, scripted multi-tenant overlays._
- [~] **P23. Persistence + replication (`sip_store`)** —
  `Store<K,V>` with in-memory / SQLite / Postgres / Redis backends;
  Jepsen-lite tests. _Leg 1 (interface + in-memory backend)_: new
  `packages/sip_store/` (14 packages total). `Store<K,V>` async
  contract — `get`, `has`, `put`, `putIfAbsent`, `delete`, `clear`,
  `size`, `snapshot`, `changes` broadcast stream, `close`. `WriteResult
  {inserted, updated, skipped}` distinguishes insert / update /
  conditional-skip. `StoreEvent` sealed family: `StorePut(key, value,
  isUpdate)` and `StoreDelete(key, cause)` where `DeleteCause` tags
  `explicit` vs `expired`. `InMemoryStore<K,V>` impl with injectable
  `clock` for deterministic TTL tests, lazy expiration on every access,
  and a configurable background `sweepInterval` (default 30 s; pass
  `Duration.zero` for tests). `close()` is idempotent and subsequent
  ops raise `StoreClosedException`. 13 unit tests cover basic ops,
  TTL (lazy + sweep), change-stream ordering, and close semantics.
  Workspace analyzer clean. _Leg 2 (durable journaled backend)_:
  `StoreCodec<V>` SPI with stock `StringStoreCodec`, `IntStoreCodec`,
  `JsonStoreCodec<V>`. `JournaledStore<V> implements Store<String,V>`
  — wraps the in-memory hot path with an append-only JSON-line log;
  records are `{"op":"p","k":..,"v":..,"e":<expireAtMicros>?}` or
  `{"op":"d","k":..}`. `JournaledStore.open(path, codec: ...)` replays
  the journal on startup (skipping already-expired puts and tolerating
  a torn tail from a mid-write crash), then opens an append sink.
  `compact()` atomically rewrites the journal as a one-line-per-key
  snapshot (temp file + `rename`); configurable `autoCompactThreshold`
  triggers compaction implicitly past N stale lines. 8 unit tests
  cover round-trip puts, reopen replay, JSON codec, TTL persistence
  across restart, manual + auto compaction, torn-tail tolerance, and
  close semantics. Single-writer assumption documented; multi-writer
  durability waits for the network backends. Open (later legs):
  SQLite backend with the same codec SPI (leg 3), Postgres backend
  + LISTEN/NOTIFY change stream (leg 4), Redis backend + keyspace
  notifications (leg 5), Jepsen-lite partition / crash tests (leg 6)._
- [x] **P24. Rate-limit + abuse control (`sip_guard`)** — `pike` +
  `pipelimit` + `secfilter` equivalent. _Leg 1 (pike-style limiter)_:
  new `packages/sip_guard/` (15 packages total). `PikeLimiter` —
  sliding sample window (`samplingWindow`) + hit cap
  (`maxHitsPerWindow`); the first hit past the cap trips an *alarm*
  that blocks the source until `holdTime` elapses (regardless of
  arrival rate), after which the window resets. Decisions are a
  sealed `RateDecision { RateAllow | RateBlocked(reason, retryAfter)
  }` with `BlockReason { overThreshold, inAlarm }` so callers can
  distinguish the trip event from steady-state holding. State is
  persisted via the `sip_store.Store<String, PikeRecord>` SPI — the
  shipped `PikeRecordCodec` makes it drop-in compatible with
  `JournaledStore`, so a restarted proxy still rejects an attacker
  mid-hold. Injectable `clock` keeps tests deterministic. _Leg 2
  (pipelimit)_: two `PipeLimit` algorithms behind a shared
  interface — `TaildropPipe` (hard cap per fixed period with
  `retryAfter` derived from period roll-over) and `LeakyBucketPipe`
  (token bucket of `capacity` tokens refilled at `tokensPerSecond`,
  `retryAfter` is the time to accumulate one token). Both ship JSON
  codecs (`TaildropStateCodec`, `LeakyBucketStateCodec`) so pipe
  state can be journaled the same way pike alarms are. _Leg 3
  (secfilter)_: immutable `SecFilter` with five rule families —
  allow source IPs (whitelist when non-empty), deny source IPs,
  deny From domains (exact, case-insensitive), deny From domain
  suffixes (matched on dot boundaries so `notevil.example` doesn't
  trip a `evil.example` suffix), deny full From URIs, deny
  User-Agent regexes. Returns a sealed `SecDecision { SecAllow |
  SecDenied(reason, detail) }`; `null` request attributes skip the
  rules that would have inspected them. _Leg 4 (proxy
  integration)_: `GuardedRouter` decorates any `Router`, running
  SecFilter → PikeLimiter → pipe chain before delegating. Any
  guard miss is turned into a local SIP reply via a shared
  `buildLocalReply()` helper extracted from `RoutedRouter._reply`
  (status-line + verbatim Via stack + From/To/Call-ID/CSeq +
  optional extra headers + `Content-Length: 0`): 403 for SecFilter
  denials (reason name in the reason phrase), 429 with `Retry-After`
  for PikeLimiter trips, 503 tagged with the offending pipe name for
  pipe overload. Responses skip all guards (only requests are
  rate-limited). 22 sip_guard unit tests + 6 GuardedRouter tests in
  sip_proxy; full proxy suite stays green at 105 tests. Workspace
  analyzer clean. Open (later legs): `MessageContext` integration so
  scripts can name guard policies inline, `secfilter` CIDR support
  (needs shared `CidrRange` extraction from `sip_route`), per-tenant
  rule reload via control-plane RPC._
- [x] **P25. NAT + media-relay control (`sip_media`)** — REST
  client for `rtpengine_dart` (the Dart-native rewrite of rtpengine,
  now in the dart-webrtc repository at
  `../dart-webrtc/rtpengine_dart`). WebRTC-first: the
  engine owns ICE-lite + DTLS-SRTP + SDP rewrite; this package is
  pure control-plane. _Leg 1 (shipped):_ `packages/sip_media/`
  (17th workspace package). `RtpengineTransport` abstraction with
  `HttpRtpengineTransport` (dart:io HttpClient, optional bearer
  token, configurable timeout) and `FakeRtpengineTransport`
  (callback-driven, no socket) for tests. `RtpengineClient` with
  typed methods: `ping`, `stats`, `listCalls`, `getCall`, `offer`,
  `answer`, `deleteCall` (idempotent — `DeleteResult.wasNoop`
  distinguishes BYE retransmits), `blockDtmf` / `unblockDtmf` /
  `blockMedia` / `unblockMedia`, `startRecording` / `stopRecording`,
  `injectDtmf`. Typed models (`OfferRequest`, `AnswerRequest`,
  `OfferAnswerFlags`, `CallDetail`, `LegStats` incl. peer addr +
  packets/bytes counters + srtp/dtls/ice booleans, `DtmfRequest`)
  with additive-only JSON parsing per rtpengine_dart's contract.
  `RtpengineException` mirrors the engine's `{"error":"..."}`
  envelope. `FakeRtpengine` is an in-memory implementation of the
  surface (idempotent re-offer-by-fromTag, idempotent DELETE, leg
  bookkeeping) for end-to-end tests of surrounding SIP logic
  without spinning up the real engine. 31 unit tests, analyzer
  clean, zero external Dart dependencies. _Leg 2 (shipped):_
  (a) SSE event consumer — `SseEventStream` with `Last-Event-ID`
  resume, comment-frame heartbeat filtering, scheduler-driven
  exponential backoff (250ms → 30s, never raw `Timer`),
  per-event `RtpengineEvent` decoding for the three documented
  kinds (`leg.timeout`, `call.deleted`, `leg.peer_relearn`) with
  flattened tag/peerAddress/timestamp/silenceMs/thresholdMs;
  `HttpSseTransport` adapter on `dart:io` HttpClient + bearer
  auth + `Last-Event-ID` header; `FakeSseByteSource` for tests.
  (b) NAT rewriter — `NatRewriter.applyRportReceived` (RFC 3581
  `received=` / `rport=` stamping, idempotent, IPv6-aware),
  `rewriteContactToSource` (NAT-helper-style Contact AOR
  rewrite preserving userinfo and URI params), `classify`
  returning `NatVerdict.{unNatted, symmetricRequested,
  detectedAsymmetric}` for the dialog-scoped force-rport
  decision. (c) `MediaAnchor` wrapping `RtpengineClient` with
  WebRTC-friendly defaults (`iceLite`, `rtcpMux`,
  `UDP/TLS/RTP/SAVPF`, `replaceOrigin`, `replaceSessionConnection`),
  plus `asBodyRewriter` factory that produces a `B2bua`-shaped
  body rewriter. (d) `B2bua` `BodyRewriter` hook — optional
  `bodyRewriter` parameter wired into the four body-forwarding
  sites (A INVITE → B; B 2xx → A; A re-INVITE/UPDATE both
  directions; B re-INVITE/UPDATE both directions) keyed by
  A-leg Call-ID, with `B2buaBodyPhase` enum; non-SDP and
  empty bodies pass through verbatim; rewriter exceptions are
  routed to `onError`. (e) Interop test scaffold under
  `test/interop/` tagged `interop`, auto-skips when the
  rtpengine_dart binary is absent at
  `../dart-webrtc/rtpengine_dart/bin/rtpengine_dart.dart`,
  spawns the real engine on a free loopback port, exercises
  ping + offer/answer/delete cycle. Since dart-webrtc's rtpengine_dart W3,
  `rtpengine_webrtc_test` checks `MediaAnchor`'s defaults end to end:
  a plain phone and a DTLS-SRTP browser (dart-webrtc's DTLS and SRTP
  clients, a dev dependency) talk through the real engine. T8 ratchet tightened — B2bua
  branch-token timestamp now flows through an injected `Clock`
  (`SystemClock` default) and `sip_b2bua/lib/src/b2bua.dart` is
  off the `DateTime.now()` allowlist. 60 sip_media unit tests +
  19 sip_b2bua tests + 10 architecture tests + 2 interop tests
  (against real binary) all green; workspace `melos run analyze`
  clean across all 17 packages._ _Leg 3 (shipped):_ `NatRewriter`
  relocated from `sip_media` to `sip_core` (it operates purely on
  `ViaHeader` / `NameAddr` / `SipUri`, so it belongs at the value
  layer) and re-exported via the `sip_core` barrel; sip_media keeps
  its higher-level helpers and no longer surfaces the rewriter.
  `StatefulProxy` gains an opt-in `stampNat: true` flag that, on
  every forwarded request, parses the top Via, calls
  `NatRewriter.applyRportReceived` against the packet's actual
  source `Endpoint`, and rewrites the line in the outgoing
  `SipWireBuilder` before our own Via is prepended. The hook fires
  on all three forwarding paths: the stateful `_onNewRequest` main
  path, the `_forwardStateless` ACK/non-INVITE shortcut, and the
  `_buildBranch` fork-and-redirect helper. Default behaviour
  (`stampNat: false`) is unchanged — 16 stateful_proxy tests stay
  green, 2 new tests cover the on/off branches; full proxy suite at
  110 tests, workspace clean across all 18 packages._
- [~] **P26. Observability (`sip_obs`)** — HEP3, structured JSON
  logs, Prometheus metrics, OpenTelemetry traces. _Leg 1 (shipped):_
  new 19th workspace package `packages/sip_obs/`, zero external
  Dart dependencies (`dart:io` + `dart:typed_data` only).
  (a) HEP3 emission per the SIPCAPTURE HEP3 spec (rev 36):
  `Hep3Encoder` builds Generic-vendor chunked frames with the
  `HEP3` magic + 16-bit total length and all the chunks Homer
  agents emit — IP family, IP proto id, src/dst v4-or-v6 addr,
  src/dst port, timestamp seconds + microseconds, protocol type
  (SIP), capture agent id, optional auth key, optional correlation
  id (Call-ID), payload. IPv4/IPv6 both supported; mismatched
  families rejected at the boundary. `Hep3Emitter` couples the
  encoder with a caller-supplied `Hep3Sink` (`udpHep3Sink` factory
  wraps a `RawDatagramSocket`); both encode failures and sink
  failures are swallowed and routed to an `onError` hook so
  capture never takes the SIP stack down. (b) Prometheus metrics
  with the standard three primitives — `Counter` (monotonic, per
  label set), `Gauge` (set/inc/dec), `Histogram` (caller-supplied
  cumulative buckets, `defaultLatencyBuckets` for 1ms..5s SIP
  transaction timing); `Labels` is canonical-sorted and label
  values are escaped per the exposition format (quote / backslash
  / newline). `MetricsRegistry.formatExposition()` renders the
  whole table in text exposition v0.0.4. `MetricsServer` is a tiny
  `dart:io` `HttpServer` exposer (default `/metrics`, default bind
  loopback so remote exposure is opt-in, correct
  `text/plain; version=0.0.4` content type, single-start guard,
  per-request errors don't kill the accept loop). 20 unit tests
  across HEP3 encoder/emitter, metrics primitives + escaping +
  validation, and the HTTP exposer; `hep3.dart` added to the R8
  `DateTime.now()` allowlist as a boundary adapter (capture
  timestamps must come from the wall clock; tests inject
  explicit values). Open (later legs): structured JSON logger
  with sip-aware fields (Call-ID, branch, dialog tags) and
  per-isolate output sinks; OpenTelemetry span emitter (will
  almost certainly need a third-party OTLP client — the
  "zero-deps" budget applies only to leg 1)._
- [ ] **P27. Control plane (`sip_rpc` + `dartsipctl`)** — JSON-RPC
  over unix socket + HTTP; CLI tool.
- [x] **P28. Dispatcher / load balancer (`sip_dispatch`)** —
  weighted destinations, OPTIONS health probes, sticky-by-Call-ID.
  _Shipped:_ new 18th workspace package `packages/sip_dispatch/`.
  `Destination` (endpoint + SRV-style `priority` + relative
  `weight` + mutable `healthy` flag). `WeightedPicker.pick(rng)` —
  lowest-priority band wins outright, ties broken by weighted
  random over the band, unhealthy destinations skipped, returns
  `null` when all are down. `StickyDispatcher` — caches Call-ID →
  `Destination` for [ttl] (default 5 min) so all in-dialog requests
  land on the same upstream; uses injected `Clock` for TTL
  bookkeeping, re-picks automatically when the bound destination
  goes unhealthy, exposes `forget(callId)` for BYE cleanup.
  `OptionsProber` — periodic probe loop driven by injected
  `Scheduler` (no raw `Timer`) calling a caller-supplied
  `ProbeSender` per destination; flips `healthy` off after
  `failureThreshold` consecutive failures (default 3) and back on
  after `successThreshold` consecutive successes (default 1);
  thrown exceptions count as failures so the loop never wedges;
  `probeOnce()` exposed for operator-triggered re-probes. 14 unit
  tests across the three components; analyzer clean; architecture
  ratchet bumped 17 → 18 packages; full workspace test suite green
  at 660+ tests across all 18 packages._
- [ ] **P29. Topology hiding (`topoh` analog)** — encrypted Via /
  Record-Route, key rotation.
- [ ] **P30. Multi-isolate transport fan-out** — N receive isolates,
  consistent-hash by source; perf gate ≥ 4× single-isolate.
- [~] **P31. Secure transports (TLS + WSS)** — `TlsSipTransport`
  on `dart:io` `SecureServerSocket` / `SecureSocket` with SNI
  dispatch, optional mutual-TLS, cert hot-reload watcher; `RFC
  7118` `WsSipTransport` over `dart:io` `HttpServer` upgrade
  (subprotocol `sip`, `Via;transport=WS/WSS`, WebSocket-URI
  Contacts). Closes the WebRTC story when combined with P34.
  _Shipped:_ (a) `TlsSipTransport` (server + outbound pool, idle
  close, `onBadCertificate` hook, self-signed loopback round-trip
  test); (b) `WsSipTransport` + `WssSipTransport` with `sip`
  WebSocket subprotocol negotiation on both client and server
  (RFC 7118 §5); (c) mutual-TLS opt-in — added
  `requestClientCertificate` and `requireClientCertificate` flags
  to `TlsSipTransport` (the latter implies the former), with
  loopback tests covering both the "client presents cert ->
  accepted" and "client omits cert -> server never sees a parsed
  message" paths; (d) `CertWatcher` — mtime-polling watcher over
  a chain + key pair that rebuilds `SecurityContext` on rotation
  and emits via `Stream<SecurityContext>`, with debounce to
  collapse write-key-then-write-cert pairs, errors surfaced on a
  separate stream so the poll loop survives transient
  `FileSystemException`s during rollover. _Open follow-ups:_ SNI
  dispatch (per-vhost cert selection on a single bind), automatic
  rebind on `CertWatcher` emission (`dart:io` does not let us
  retrofit an already-bound `SecureServerSocket`, so the drain +
  rebind is a one-layer-up concern), `Via;transport=WS/WSS` and
  WebSocket-URI Contact handling at the routing / registrar layer
  (transport already stamps the right `TransportProtocol`).
- [x] **P32. Presence / messaging slice** — RFC 3265 / 6665
  SUBSCRIBE/NOTIFY event framework (`sip_event` package), RFC 3856
  presence event + RFC 3863 PIDF body codec, RFC 3903 PUBLISH with
  ETag-backed PIDF storage on `sip_store`, RFC 3428 MESSAGE
  transaction, `pua`-style outbound that emits NOTIFYs off a PIDF
  broadcast stream.
  - _Leg 1 (shipped):_ `sip_event` package with `Event` +
    `Subscription-State` header codecs (RFC 6665 §8.2.1 / §8.2.3
    including `id`, `expires`, `reason`, `retry-after`),
    `Subscription` model + `SubscriptionId`, `EventPackage`
    interface + `EventPackageRegistry`, `InMemorySubscriptionStore`
    (upsert / lookup by resource / `bumpCseq` / `sweep` / `listAll`),
    `SubscribeHandler` covering the inbound SUBSCRIBE state machine
    (405 / 400 / 489 / 423 + `Min-Expires` / 481 / 200 with
    allocated to-tag and `Expires` / `Contact`), `NotifyComposer`
    that emits in-dialog NOTIFY bytes with `Event` and
    `Subscription-State`. Arch ratchet bumped to 16 packages.
  - _Leg 1.5 (shipped):_ `SubscriptionExpiryWatcher` — scheduler-
    agnostic `tick(now)` that flips timed-out active rows to
    terminated (returning them so the caller can emit a final
    NOTIFY per RFC 6665 §4.4.1) and sweeps terminated rows after a
    configurable retention (default 32 s ≈ Timer F).
  - _Leg 2 step 1 (shipped):_ `PidfDocument` emitter and
    tolerant parser for RFC 3863 PIDF — canonical XML output
    (tuples, basic open/closed status, contact + priority, note,
    UTC `timestamp`); parser accepts spec examples, ignores
    foreign-namespace extensions (RPID `<dm:person>` etc.),
    decodes the five named entities + numeric char refs + CDATA,
    and rejects malformed XML / wrong root namespace / missing
    `entity` / unknown `<basic>` / out-of-range `priority`.
    Includes a small XML reader scoped to the PIDF subset (no
    external dep). 62 tests across the package.
  - _Leg 2 step 2 (shipped):_ RFC 3903 PUBLISH — `Publication`
    record, `PublicationStore` interface +
    `InMemoryPublicationStore` (keyed on `(eventPackage, etag)`
    with `listByResource` + `sweep`), `PublishHandler`
    implementing the four EPA operations (initial / refresh /
    modify / remove) with ETag rotation on every refresh and
    modify, response codes 200 / 400 / 405 / 412 / 423 + `Min-
    Expires` / 489 + `Allow-Events`, expiry checked at lookup
    time (412 even before sweep), `Expires` defaulted from the
    package and clamped to `maxExpires`. 79 tests across the
    package.
  - _Leg 2 step 3 (shipped):_ RFC 3428 MESSAGE — stateless
    `MessageHandler` with configurable accepted content types
    (defaults: `text/plain`, `text/html`, `message/cpim`),
    `maxBodyBytes` guard (default 1300 per RFC 3428 §8), and an
    optional `MessageDeliverer` callback returning a
    `MessageDelivery` enum that maps to 200/202/403/404/480/486.
    Protocol-layer rejections (405 + `Allow`, 413, 415 +
    `Accept`, 400) short-circuit before the deliverer runs.
    `IncomingMessage` surfaces normalized From/To AORs, Call-ID,
    content type, body, and the raw request. 89 tests across the
    package.
  - _Leg 2 step 4 (shipped):_ Digest auth hook —
    `SubscribeHandler`, `PublishHandler`, and `MessageHandler`
    all accept an optional `DigestChallenger` plus
    `authHeaderName` (defaults to `authorization`; pass
    `proxy-authorization` for proxy mode). On a non-`ok`
    verdict the handler short-circuits with 401 +
    `WWW-Authenticate` (or 407 + `Proxy-Authenticate`) before
    any state-changing work.
  - _Leg 2 step 5 (shipped):_ Forking subscriptions
    (RFC 6665 §4.4.1) — `SubscriptionStore.listForkSiblings({
    callId, fromTag, eventPackage, eventId })` returns every
    non-terminated subscription sharing the same SUBSCRIBE
    identity tuple regardless of to-tag, letting a notifier or
    UAC correlate the dialogs a proxy may have spun up.
  - _Leg 2 step 6 (shipped):_ Outbound presence user agent —
    `PresenceAgent` joins `PublicationStore` to
    `SubscriptionStore` and emits a `List<PresenceFanoutEntry>`
    per resource. Pluggable `PresenceComposer`: default
    `latestPublicationWins` (furthest `expiresAt`), bundled
    `mergePidfPublications` parses every PIDF publication and
    concatenates tuples into one `<presence>` document, falling
    back to latest-wins on parse failure or non-PIDF content.
  - _Leg 2 step 7 (shipped):_ NOTIFY transport wiring —
    `NotifyDispatcher` takes a `NotifyComposer`, a
    `NotifyDialogLookup` (per-subscription
    Via/Contact/target/local/remote/maxForwards), and a
    `NotifyTransport` callback `(Uint8List, SipUri) → Future`.
    `dispatch()` / `dispatchAll()` resolve dialog state, run
    the composer (with the body produced by `PresenceAgent`),
    bump the subscription's `localCseq`, and hand wire bytes
    to the transport. Per-entry `NotifyDispatchResult` records
    `no-dialog` / `subscription-gone` skips. 101 tests across
    the package.
- [ ] **P33. SCTP transport** — deferred; needs FFI shim (no
  `dart:io` SCTP). Pull forward only when a user asks.
- [ ] **P34. Outbound + GRUU (RFC 5626 / 5627)** — `;ob` Contact
  flow registration, Path-header pinning on the registrar, PUB-GRUU
  + TEMP-GRUU generation; loopback test of two NATed clients
  reaching each other by GRUU through dart_sip. Lands alongside
  P31 WSS so WebRTC clients have a real outbound path.
- [ ] **P35. Packaging + distribution** — `dart compile exe`,
  Dockerfile, deb/rpm via nfpm, systemd, Helm chart.
- [ ] **P38. RADIUS (`sip_radius`)** — RFC 2865 codec, RFC 2866
  accounting client, optional authentication path that plugs into
  `sip_auth` so REGISTER can verify against a RADIUS server.
  Pure UDP, no FFI. Bounded scope; one session.
- [ ] **P39. Diameter base + Rf charging (`sip_diameter`)** —
  RFC 6733 AVP codec + dictionary, peer state machine with
  capabilities exchange (CER/CEA), device-watchdog (DWR/DWA),
  realm-based routing table, TCP transport (SCTP deferred behind
  P33). First application: Rf (3GPP 32.299) offline charging so
  `sip_proxy` / `sip_b2bua` / `sip_uas` can emit ACR-Start / -Interim
  / -Stop. Multi-leg: codec → peer FSM → first application.
- [ ] **P40. Presence stack (`sip_presence`)** — full presence
  product on top of the P32 SUBSCRIBE/NOTIFY/PUBLISH plumbing.
  PIDF + CPIM + RPID document model, presentity / watcher store,
  NOTIFY rate limiting per watcher, optional XCAP server
  (RFC 4825) for `pres-rules` / `rls-services` /
  `pidf-manipulation`, RLS (resource list server, RFC 4662).
  Multi-leg: documents → presentity + NOTIFY pump → XCAP → RLS.
- [ ] **P41. IMS (`sip_ims` + behaviour packages)** — the 3GPP
  IMS surface. Leg 1: 3GPP header pack (`P-Asserted-Identity`,
  `P-Preferred-Identity`, `P-Charging-Function-Addresses`,
  `P-Charging-Vector`, `P-Visited-Network-ID`, `P-Access-Network-Info`,
  `Service-Route`, `Path`, `P-Associated-URI`) as typed
  `sip_core` headers + IMS-AKA digest auth flavor in `sip_auth`.
  Leg 2: P-CSCF behaviour (edge proxy, IPSec/TLS termination,
  service-route enforcement) — depends on P29 topology hiding.
  Leg 3: S-CSCF behaviour (Service-Route stamping, IFC evaluation,
  AS triggering) — depends on **P39 Diameter Cx** for HSS lookup.
  Leg 4: I-CSCF (HSS-based S-CSCF selection). Each leg is a
  multi-session piece; do not pull forward without committing to
  the dependency chain.
- [ ] **P36+. SCA / MSRP / STIR-SHAKEN (RFC 8224)** — remaining
  deferred specialization phases; pull forward only on a concrete
  user request.
- [x] **P37. Digest authentication (`sip_auth`)** — RFC 7616 /
  7235 challenge / verify, replay tracking, registrar + proxy
  integration. Table-stakes for any registrar fronting real
  endpoints; landed ahead of P32 because presence / messaging
  assume authenticated dialogs. _Legs shipped:_ (1) header codec
  in `sip_core.AuthHeader` round-trips `WWW-Authenticate`,
  `Proxy-Authenticate`, `Authorization`, `Proxy-Authorization`
  with comma-separated digest params and per-RFC-7616 quoting
  rules (`realm` / `nonce` / `uri` / `response` / `cnonce` /
  `opaque` / `username` quoted; `qop` / `nc` / `algorithm` / `stale`
  tokens unquoted); (2) `DigestChallenger.buildChallenge({stale})`
  mints `realm` + `nonce` + `algorithm` + `qop` + optional
  `opaque`, delegating nonce generation to a pluggable
  `NonceStore` (default `InMemoryNonceStore` with 5-min TTL,
  cryptographic random, URL-safe base64 nonce values); (3)
  `DigestChallenger.verifyRequest(req, headerName:)` consumes
  parsed credentials, looks up the user via a
  `PasswordLookup(username, realm)` returning `Credentials.password`
  or `Credentials.ha1` (HA1-only mode matches Kamailio's
  `subscriber.ha1`), recomputes the response with the request's
  algorithm/qop/nc/cnonce, constant-time-compares against the
  client's `response`, and returns `DigestVerdict { ok | missing |
  badCredentials | stale }`; (4) `InMemoryNonceStore` enforces
  strictly monotonic `nc` per nonce (replay rejected) and TTL
  staleness (re-challenge with `stale=true`); (5) `AuthRouter`
  decorator on `sip_proxy.Router` runs the challenger per request,
  bypasses `ACK` / `CANCEL` per RFC 3261 §22.1, lets responses
  flow, and on a non-OK verdict emits a local reply via the
  shared `buildLocalReply` helper — 401 + `WWW-Authenticate` in
  endpoint mode, 407 + `Proxy-Authenticate` in proxy mode (the
  default); (6) `sip_registrar.Registrar` accepts an optional
  `authenticator: DigestChallenger` and rejects unauthenticated
  REGISTERs with 401 + `WWW-Authenticate` before any binding
  mutation. Algorithms shipped: MD5 + SHA-256 (with `-sess` left
  as a follow-up); qop=auth shipped (auth-int deferred until a
  real client asks for it). 18 sip_auth unit tests (digest
  computation, challenger / responder round-trip in both
  algorithms, wrong password / unknown user / replayed nc / stale
  nonce, proxy-authorization header path, `stale=true` rendering)
  + 6 AuthRouter tests in sip_proxy. Workspace analyzer clean
  across all 15 packages; sip_proxy regression suite at 111 tests.
  Open (later legs): SHA-512-256 + `-sess` variants, qop=auth-int,
  stateless HMAC-based nonces (HMAC(secret, ts + client-ip)) so
  multi-instance proxies share verification without sticky
  routing, an `authenticated-user` attribute on `MessageContext`
  so route scripts can branch on identity._
- [x] **P42. B2BUA call control for PBX use (`sip_b2bua`,
  `sip_transport`)** — what a PBX built on the B2BUA needs beyond
  plain bridging. _Legs shipped:_ (1) `routeInvite` returns a sealed
  `B2buaRouteResult`: `B2buaRoute` (one target, unchanged for
  existing callers), `B2buaReject(status, reason, extraHeaders)` for
  401/407 digest challenges and policy rejections, and `B2buaFork`
  for several targets; (2) parallel forking (first 2xx wins, the
  rest are CANCELled, a late 2xx is ACKed and released with BYE,
  6xx ends the fork) and sequential forking (next target on
  failure, 6xx stops the hunt), with the best final response
  returned when nobody answers; (3) ring timeouts per B2BUA, per
  route and per fork, which CANCEL pending B-legs and answer the
  A-leg with `noAnswerStatus` (480 by default), plus
  `cancelPending(aCallId)` / `pendingCallIds`; (4)
  `SipTransportDemux` splits one transport into lane views, and the
  B2BUA uses it when `aTransport` and `bTransport` are the same
  instance, so both legs share one socket (NAT-friendly). 14 new
  sip_b2bua tests + 5 demux tests. Open: per-target early-media
  (183 + SDP) relay during forks, and forking-aware media anchoring
  (one rtpengine branch per fork leg)._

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
