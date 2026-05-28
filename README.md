# dart_sip

Pure-Dart, Kamailio-inspired SIP server. Work-in-progress scaffold.

## Layout

- `packages/sip_core` — message model, byte-oriented parser, URI, typed
  headers (Via, From/To/Contact, CSeq, Authorization/WWW-Authenticate).
- `packages/sip_transport` — transport layer. Ships UDP, TCP, TLS,
  WS, and WSS behind one `SipTransport` interface; TCP/TLS share a
  `StreamSipTransportBase` (Content-Length framing via
  `SipStreamFramer`, per-peer pool, idle close); WS/WSS share a
  `WebSocketSipTransportBase` (frame-delimited, RFC 7118 keep-alive
  tolerance, binary-only outbound).
- `packages/sip_proxy` — routing layer.
  - **Stateless** RFC 3261 §16.11 proxy (forward by Request-URI,
    decrement Max-Forwards, push/pop Via, RFC 3581 response routing).
  - **Stateful** RFC 3261 §16 proxy built on `sip_transaction`:
    server-tx absorbs request retransmissions, client-tx drives
    outbound retransmits and synthesizes 408 on timeout / 503 on
    transport failure; CANCEL routing (§16.10), Record-Route /
    loose-routing (§16.4), stateless 2xx-ACK forwarding (§17.1.1.3).
  - **Parallel forking** (§16.7) when constructed with a
    `resolveTargets:` callback: N parallel INVITE client transactions
    share one server transaction, best-response aggregation (lowest
    class wins; 2xx and 6xx commit immediately and CANCEL the rest;
    503 deprioritised unless sole response), CANCEL fan-out on
    upstream CANCEL, per-branch Timer C (§16.6 step 11).
- `packages/sip_transaction` — RFC 3261 §17 transaction layer.
  INVITE/non-INVITE × client/server FSMs with injectable
  `Clock`/`Scheduler`, transaction key matching, `TransactionManager`.
- `packages/sip_auth` — RFC 3261 §22 / RFC 7616 HTTP Digest auth:
  server-side `DigestChallenger` + pluggable `NonceStore` (TTL +
  per-nonce `nc` watermark for replay protection), client-side
  `DigestResponder` test helper. MD5 and SHA-256.
- `packages/sip_registrar` — RFC 3261 §10.3 SIP Registrar.
  `InMemoryLocationService` (AOR → bindings) and a `Registrar` that
  processes REGISTER (Min-Expires 423, `*` wildcard de-registration,
  Call-ID/CSeq ordering, query mode) and optionally challenges via
  `sip_auth`.
- `packages/sip_dialog` — RFC 3261 §12 dialog layer: `DialogId`,
  `Dialog` with UAS/UAC constructors, early→confirmed→terminated
  state machine, target refresh, monotonic-CSeq enforcement, and an
  in-dialog request builder that handles loose and strict route
  sets. `InMemoryDialogStore`.
- `packages/sip_uas` — RFC 3261 §8.2 UAS runner: binds `sip_dialog`
  to a `SipTransport`; dispatches INVITE / in-dialog / ACK /
  non-dialog requests to app callbacks; ships a `UasReply` value
  type and a public response builder. Two runners on a shared
  context: `UasRunner` (no FSM) and `TransactionalUasRunner`
  (drives every inbound request through `sip_transaction`'s §17.2
  server FSMs — absorbs request retransmissions, runs Timer G
  non-2xx response retransmits, Timer H ACK timeout, Timer J / I
  termination).
- `packages/sip_uac` — RFC 3261 §8.1 / §13 / §9 UAC initiator:
  builds out-of-dialog requests with auto-stamped Call-ID /
  From-tag / top-Via branch, correlates responses to client
  transactions, builds UAC-side dialogs on the first tag-bearing
  response, auto-emits the in-transaction ACK on non-2xx INVITE
  finals, exposes end-to-end `ack()` (§13.2.2.4) and `cancel()`
  (§9.1). Ships two runners on a shared `UacRequestHandle` API:
  `UacRunner` (no FSM; useful for reliable transports and tests)
  and `TransactionalUacRunner` (drives every request through
  `sip_transaction` — Timer A/E retransmissions, Timer B/F
  timeouts surfaced as `UacTransactionTimeoutException`,
  in-transaction non-2xx ACK as part of the FSM, CANCEL as its
  own non-INVITE client tx).
- `packages/sip_dns` — RFC 3263 SIP server location. Pluggable
  `DnsResolver` interface (NAPTR / SRV / A), an
  `InMemoryDnsResolver` for tests, an A-only `SystemDnsResolver`
  built on `dart:io InternetAddress.lookup`, and `SipResolver`
  which implements the §4 selection algorithm: URI transport
  selection (scheme / `transport=` param), numeric-IP / explicit-
  port shortcuts, NAPTR (`SIP+D2U` / `SIP+D2T` / `SIPS+D2T` /
  `SIP+D2W` / `SIPS+D2W`), SRV with RFC 2782 weighted random
  selection within a priority group, and A-record fallback with
  the default port for the chosen transport.
- (later) `sip_store`, `sip_rpc`, `sip_app`.

## Bootstrap

```powershell
dart pub global activate melos
melos bootstrap
melos run analyze
melos run test
```

Or per-package:

```powershell
cd packages/sip_core
dart pub get
dart test
```

## Status

- **Phase 0** — monorepo scaffold. ✅
- **Phase 1** — `sip_core`: byte-oriented parser, URI, typed headers,
  message accessors; 23 tests; AOT bench ~8.4 µs / wire parse. ✅
- **Phase 2** — `sip_transport`: single-Isolate UDP transport
  (`UdpSipTransport`) with loopback round-trip test and an
  `options_responder` example. ✅ (Isolate fan-out deferred to 2.5.)
- **Phase 3** — `sip_proxy`: `SipWireBuilder` for edit-and-reserialize,
  `StatelessProxy` (§16.11), `SipProxyRunner` glue, full UAC→Proxy→UAS
  end-to-end test (INVITE forward + 200 OK relay + 483 Too Many Hops).
  ✅
- **Phase 4** — `sip_transaction`: RFC 3261 §17 transaction layer.
  All four FSMs (INVITE/non-INVITE × client/server) with timers driven
  by an injectable `Scheduler` (real `SystemScheduler` for prod, in-test
  `FakeScheduler` advances virtual time deterministically). RFC 3261
  §17.2.3 transaction-key matching (ACK→INVITE collapse), ACK builder
  for non-2xx finals, `TransactionManager` table. 30 tests. ✅
- **Phase 4.5** — `StatefulProxy` + `StatefulProxyRunner` in
  `sip_proxy`. INVITE & non-INVITE proxying with absorbed request
  retransmissions, response relay (Via popped per hop), synthetic
  408 / 503 / 483 / 400 failure responses. 8 new tests. ✅
- **Phase 4.6** — `StatefulProxy` dialog/routing support: CANCEL
  matching against in-flight INVITE server tx with 200 OK locally and
  upstream CANCEL with the outbound INVITE's branch + CSeq (§16.10);
  configurable Record-Route insertion on dialog-creating methods
  (§16.6.4); loose-routing pop of our own top `Route` header and
  routing to next-hop URI when present (§16.4); stateless forwarding
  of 2xx ACK end-to-end (§17.1.1.3). 6 new tests (24 in `sip_proxy`,
  80 across the workspace). ✅
- **Phase 5** — `sip_auth` (Digest, RFC 3261 §22 / RFC 7616) and
  `sip_registrar` (RFC 3261 §10.3 REGISTER): in-memory location
  service, Min-Expires 423, `*` wildcard de-registration, Call-ID +
  CSeq ordering, optional Digest challenge integration, and a
  `RegistrarRunner` that binds the registrar to any `SipTransport`.
  18 + 19 = 37 new tests (117 across the workspace). ✅
- **Phase 6** — `TcpSipTransport` (RFC 3261 §18.2) on top of a
  reusable `SipStreamFramer`: listening server + on-demand outbound
  dial with per-peer connection pooling and an idle-close timer.
  8 framer + 5 TCP integration tests (130 across the workspace).
  TLS → 6.5, WS → 6.6. ✅
- **Phase 6.5** — `TlsSipTransport` (RFC 3261 §26.2) sharing the new
  `StreamSipTransportBase` with TCP: `SecureServerSocket` /
  `SecureSocket` underneath, server `SecurityContext` required,
  optional client context + `onBadCertificate` for self-signed
  deployments. 3 TLS integration tests (133 across the workspace).
  WS → 6.6. ✅
- **Phase 6.6** — `WsSipTransport` and `WssSipTransport` (RFC 7118).
  Frame-delimited; tolerates `CRLF` / `CRLFCRLF` keep-alive text
  frames; emits binary frames outbound; refuses non-`sip` subprotocol
  upgrades; returns 426 to plain HTTP. 6 WS + 1 WSS integration
  tests (140 across the workspace). ✅
- **Phase 7** — `sip_dialog` (RFC 3261 §12): `DialogId`, `Dialog`
  with UAS/UAC constructors, early→confirmed→terminated state
  machine, monotonic-CSeq enforcement, target refresh, and an
  in-dialog request builder that honors loose and strict route
  handling per §12.2.1.1 / §16.12. 18 new tests (158 across the
  workspace). ✅
- **Phase 8** — `sip_uas` (RFC 3261 §8.2): `UasRunner` binds
  `sip_dialog` to a `SipTransport` and dispatches INVITEs (with
  per-INVITE early dialog + provisional support), in-dialog requests
  (BYE / re-INVITE target refresh / monotonic CSeq), ACK on 2xx, and
  non-dialog requests to app callbacks. Ships a `UasReply` value
  type and a public response builder. 13 new tests (171 across the
  workspace). ✅
- **Phase 9** — `sip_uac` (RFC 3261 §8.1 / §13 / §9): `UacRunner`
  builds out-of-dialog requests, mints Call-ID / From-tag /
  top-Via branch, correlates responses to client transactions by
  (branch, CSeq.method), surfaces each transaction as a typed
  handle, builds UAC-side dialogs from the first tag-bearing
  response (early on 1xx-with-tag, confirmed on 2xx per §12.1.2),
  auto-emits the in-transaction ACK on non-2xx INVITE finals
  (§17.1.1.3), and exposes end-to-end `ack()` (§13.2.2.4) and
  `cancel()` (§9.1). 13 new tests (184 across the workspace). ✅
- **Phase 10** — `sip_uac` × `sip_transaction`: extracted the
  request-bytes builder + UAC handle types into reusable modules
  (`request_ctx.dart`, `handle.dart`) and added
  `TransactionalUacRunner`, which drives every request through
  RFC 3261 §17 client FSMs. Timer A / E retransmissions, Timer B /
  F timeouts (surfaced as `UacTransactionTimeoutException`) and
  the in-transaction non-2xx ACK (§17.1.1.3) are now the FSM's
  job; CANCEL runs as its own non-INVITE client transaction
  (§9.1) so its retransmissions and Timer F are tracked too; the
  2xx end-to-end ACK still ships transaction-less per §13.2.2.4.
  8 new tests (192 across the workspace). ✅
- **Phase 11** — `sip_uas` × `sip_transaction`: extracted the
  invite-context + handler typedefs into `uas_context.dart` so
  both runners share the same handler surface, and added
  `TransactionalUasRunner`, which routes every reply through a
  RFC 3261 §17.2 server FSM. INVITE retransmissions are absorbed
  by the server tx (handler runs once); non-2xx finals are
  retransmitted on Timer G and bounded by Timer H; the
  in-transaction non-2xx ACK collapses the tx to Confirmed and
  Timer I terminates it (§17.2.1); non-INVITE final responses sit
  in Completed until Timer J (§17.2.2); end-to-end 2xx ACKs
  arrive as fresh requests (no server tx per §17.1.1.2) and are
  dispatched to `onAck` via the dialog lookup. 8 new tests (200
  across the workspace). ✅
- **Phase 12** — `sip_dns` (RFC 3263): pluggable `DnsResolver`
  interface, in-memory test resolver, A-only system resolver
  (degrades NAPTR/SRV to empty), and `SipResolver` implementing
  the §4 SIP URI → ordered `List<Endpoint>` algorithm. Covers URI
  transport selection, numeric-IP / explicit-port shortcuts,
  NAPTR filtering by service (`SIP+D2U` / `SIP+D2T` / `SIPS+D2T` /
  `SIP+D2W` / `SIPS+D2W`), SRV expansion with RFC 2782 weighted
  random selection within a priority group, and A-record
  fallback. 14 new tests (214 across the workspace). ✅
- **Phase 13** — `sip_proxy` parallel forking (RFC 3261 §16.7).
  New `ForkTargetResolver` ctor hook on `StatefulProxy`: when set,
  every INVITE fans out across N targets as parallel client
  transactions sharing one server transaction. Each branch gets a
  unique Via branch (`<base>.f<i>`). Response aggregation per §16.7
  step 6 — 2xx commits and CANCELs the rest (§16.7 #5; subsequent
  2xx are also forwarded), 6xx commits and CANCELs the rest, 3xx-5xx
  accumulate until every branch finalises and then the lowest class
  wins (503 is deprioritised unless it is the only response).
  Upstream CANCEL fans out to every pending branch (§16.10).
  Per-branch Timer C (§16.6 step 11, default 3 min, reset on 1xx>100)
  sends CANCEL if a branch goes silent. `ForkAction` added to the
  stateless `Router` action set for symmetry. 6 new tests
  (220 across the workspace). ✅
- **Phase 14** — `sip_proxy` 401/407 challenge aggregation
  (RFC 3261 §16.7 step 7). When the best response selected by the
  forking aggregator is a 401 or 407, every `WWW-Authenticate` and
  `Proxy-Authenticate` header from every 401/407 response received
  in this response context is merged into the forwarded final.
  Non-401/407 responses contribute nothing. 2 new tests
  (222 across the workspace). ✅
- **Phase 15** — `sip_proxy` serial forking. New `ForkingMode` enum
  (`parallel` / `serial`) on `StatefulProxy`. In `serial` mode, the
  fork resolver's targets are tried one at a time: the next branch
  is launched only after the current one finalises with a non-2xx
  / non-6xx response. 2xx and 6xx still commit immediately and
  drop the rest of the queue; upstream CANCEL also drops the queue
  and cancels the current branch. 3 new tests (225 across the
  workspace). ✅
- **Phase 16** — `sip_proxy` 3xx redirect recursion. New ctor flags
  `followRedirects` (off by default) and `maxRedirects` (default 5).
  When a fork branch returns a 3xx, the proxy parses every `Contact:`
  header (top-level-comma split, q-value sorted), runs each contact
  URI through the same `ForkTargetResolver`, and spawns fresh
  branches with the contact URI as the new Request-URI. Per-hop
  Max-Forwards decrement and a per-context hop counter prevent
  loops; on cap the highest-quality 3xx falls through as the best
  response. Parallel mode launches all redirect targets at once;
  serial mode pushes them to the head of the queue (highest q
  first). 3 new tests (228 across the workspace). ✅
- **Phase 17** — Parser hardening. New seeded fuzz harness in
  `sip_core` exercising `SipParser.parse` and `SipUri.parse` against
  ~14 000 inputs per run across seven generators: pure random bytes,
  truncated valid messages, bit-flipped valid messages, header-line
  replacement (garbage value, no colon, empty name, oversized name,
  oversized value), pathological `Content-Length` values, random
  URI bytes, and mutated valid URIs. The contract under test is
  narrow: parsing must either return a `SipMessage` / `SipUri` or
  throw a `SipParseError` — never `RangeError`, `StateError`,
  `FormatException`, or any uncaught exception. Seeds are
  deterministic per case for reproducibility. 7 new tests
  (235 across the workspace). ✅
- **Phase 18** — Loopback UDP integration. Three real
  `UdpSipTransport` sockets on `127.0.0.1` (UAC, proxy, UAS) wired
  to a `StatefulProxy` backed by a real `TransactionManager` +
  `SystemScheduler`. A raw INVITE is sent from the UAC socket to
  the proxy; the proxy forwards it to the UAS, which replies 200
  OK; the proxy then relays the 200 back to the UAC — all through
  actual datagrams. Asserts the proxy inserted its own Via,
  decremented Max-Forwards, and popped its Via on the response.
  Pins the assembled-stack contract end-to-end (transport ↔
  transaction manager ↔ proxy ↔ wire framing). 1 new test
  (236 across the workspace). ✅
- **Phase 19** — Transaction FSM property tests. New seeded random
  walks against all four RFC 3261 transaction state machines
  (`InviteClient`, `NonInviteClient`, `InviteServer`,
  `NonInviteServer`) — 200 sequences × 12 steps per FSM, 9 600
  micro-steps total. Each step picks a legal TU / network event
  (provisional / 2xx / non-2xx final, INVITE retransmit, ACK,
  time advance) and after every step asserts: at most one
  `TransactionTerminatedEvent` and it is the LAST event in the
  stream; for clients at most one `FinalResponseEvent` and one
  `TransactionTimeoutEvent`; for INVITE server at most one
  `AckReceivedEvent`. After draining the fake scheduler the FSM
  must be in `terminated` with zero pending timers. The harness
  caught two real "well-behaved TU" assumptions that the existing
  unit tests didn't pin (sendResponse after Confirmed, non-INVITE
  server parked in Proceeding) — now codified in the test's
  finalize step. 4 new tests (240 across the workspace). ✅
- **Phase 20** — Minimal B2BUA package (`sip_b2bua`). New
  `B2bua` glues a `TransactionalUasRunner` (A-leg) to a
  `TransactionalUacRunner` (B-leg) through a pluggable
  `routeInvite` callback. Happy path: A-side INVITE arrives →
  100 Trying back to caller → fresh INVITE minted toward the
  routed destination on the B-side transport (new Call-ID /
  Via / From-tag; body and Content-Type mirrored) →
  provisional responses 1xx are relayed back to A → on 2xx
  the B-leg ACK is emitted end-to-end and a 200 OK with the
  callee's body is sent on the A-leg; on non-2xx final the
  code/reason are mirrored. Null route yields 404. 3 new tests
  (243 across the workspace). Out of scope for this slice:
  BYE / CANCEL / re-INVITE bridging and mid-dialog request
  forwarding — deferred to Phase 21. ✅
- **Phase 21** — BYE / CANCEL bridging in `sip_b2bua`. The B2BUA
  now wires `onInDialogRequest` and `onNonDialogRequest` on the
  A-side UAS so a caller-initiated BYE on the established dialog
  is forwarded as a fresh BYE on the B-leg (built via
  `Dialog.buildRequest` and shipped through a managed non-INVITE
  client transaction); the B-leg response is mirrored back to the
  A-leg and both dialogs are terminated on 2xx. A caller-initiated
  CANCEL before the INVITE is answered is matched by Call-ID to
  the in-flight B-leg INVITE handle, `bHandle.cancel()` is fired,
  and the A-leg sees 200 OK to the CANCEL plus the eventual 487
  Request Terminated to the INVITE. 2 new tests (245 across the
  workspace). Out of scope for this slice and deferred to
  Phase 22: callee-initiated BYE / CANCEL (B→A direction),
  re-INVITE / UPDATE bridging, OPTIONS keep-alive, TCP / TLS. ✅
- **Phase 22** — Callee-initiated BYE bridging (B→A direction).
  The B2BUA now also instantiates a `TransactionalUasRunner` on
  the B-side transport (sharing the B-side dialog store with the
  existing B-side UAC runner) plus a `TransactionalUacRunner` on
  the A-side transport (sharing the A-side dialog store with the
  A-side UAS runner). When a BYE arrives on the B-side dialog the
  bridge is looked up by B-side `DialogId`, a fresh BYE is built
  via `Dialog.buildRequest` on the A-side dialog and shipped
  through a managed non-INVITE client transaction on the A-side
  transport; the A-side response is mirrored back as the B-leg
  BYE response and both dialogs are torn down on 2xx. The bridge
  cleanup is symmetric across `_takeBridgeByADialog` /
  `_takeBridgeByBDialog`, so terminating from either side removes
  both mappings. 1 new test (246 across the workspace). Out of
  scope for this slice and deferred to Phase 23: re-INVITE /
  UPDATE bridging, OPTIONS keep-alive, TCP / TLS. ✅
- **Phase 23** — Re-INVITE / UPDATE bridging in `sip_b2bua`.
  Both `onInDialogRequest` handlers now switch on method:
  `BYE` reuses the Phase 21/22 termination path; `INVITE` runs
  through a new `_sendInviteOnDialog` (managed INVITE client
  transaction on the peer leg, body and Content-Type forwarded
  verbatim) and on 2xx ships an end-to-end ACK via
  `_sendDialogAck` (fresh top-Via branch, original INVITE CSeq
  echoed); `UPDATE` runs through the shared
  `_sendInDialogNonInvite` (which `BYE` now also uses) and
  mirrors body / Content-Type in both directions. A small
  `_resolvePeer(localId, isAtoB)` helper folds the symmetric
  A↔B routing so the same `_bridge*` methods serve both
  directions. 2 new tests (248 across the workspace). Out of
  scope for this slice and deferred to Phase 24: target-refresh
  from response Contact, REFER bridging, OPTIONS keep-alive,
  TCP / TLS. ✅
- **Phase 24** — Target-refresh from response Contact in
  `sip_b2bua`. After a 2xx final on a peer-leg re-INVITE or
  UPDATE, the bridge now calls
  `dialog.updateRemoteTarget(fin.parseContacts().first)` on the
  peer dialog (RFC 3261 §12.2.1.2), so subsequent in-dialog
  requests on that leg target the refreshed contact. Malformed
  or absent Contact leaves the existing target untouched. 1 new
  test (249 across the workspace). ✅
- **Phase 25** — REFER bridging in `sip_b2bua` (RFC 3515).
  Both in-dialog dispatchers now route `REFER` through a new
  `_bridgeRefer`, which forwards `Refer-To` (and `Referred-By`
  when present) plus body / Content-Type to the peer leg via
  the generalized `_sendInDialogNonInvite` (now accepting
  `extraHeaders`). Missing `Refer-To` is rejected locally with
  `400`. The implicit `NOTIFY` subscription is intentionally
  left to the endpoints end-to-end. 2 new tests (251 across
  the workspace). ✅
- **Phase 26** — OPTIONS keep-alive in `sip_uac` (RFC 5626
  §4.4.1 / §4.4.2). New `KeepAlivePinger` periodically issues
  an OPTIONS probe through a `TransactionalUacRunner` so every
  probe rides a managed non-INVITE client transaction — Timer E
  retransmissions, Timer F timeout, and transport-send failures
  all surface uniformly. Exposes `Stream<KeepAliveEvent>` with
  `KeepAliveAlive(SipResponse)` / `KeepAliveFailed(error,
  consecutiveFailures)`, and a `consecutiveFailures` getter
  that resets on every successful probe. Tick source is
  injectable so tests can drive probes deterministically
  against a `FakeScheduler`. Policy-free by design: the caller
  decides when to declare the flow dead and re-register.
  3 new tests (254 across the workspace). ✅
- **Phase 27** — Implicit-subscription NOTIFY relay in
  `sip_b2bua` (RFC 6665 §8 / RFC 3515 §2.4.4). Both in-dialog
  dispatchers now route `NOTIFY` through a new `_bridgeNotify`
  that forwards `Event`, `Subscription-State`, and (when
  present) `Subscription-Expires` to the peer leg, plus body
  and Content-Type (typically `message/sipfrag`). Missing
  `Event` or `Subscription-State` is rejected locally with
  `400`. This closes the end-to-end REFER story: the referee
  side's progress NOTIFYs now reach the referrer side
  unchanged. 2 new tests (256 across the workspace). ✅
- **Phase 28** — UAC-side PRACK auto-emit in
  `TransactionalUacRunner` (RFC 3262). Opt-in `autoPrack: true`
  ctor flag: on a reliable provisional (1xx with `Require:
  100rel` and an integer `RSeq`) the runner auto-builds a
  PRACK on the early dialog with `RAck: <rseq> <inv-cseq>
  INVITE` and dispatches it as its own non-INVITE client
  transaction. Duplicate `RSeq`s caused by UAS retransmission
  are deduped per dialog. UAS-side reliable provisional
  sending (RSeq generation + retransmit-until-PRACK) remains
  out of scope. 3 new tests (259 across the workspace). ✅
- **Phase 29** — UAS-side reliable provisionals in
  `TransactionalUasRunner` (RFC 3262 §3 / §7). New
  `UasInviteContext.sendReliableProvisional(reply)`: the
  runner stamps `Require: 100rel` + a fresh per-dialog
  `RSeq`, drives the INVITE server FSM with the initial 1xx,
  schedules T1/2T1/…/T2 retransmits, and resolves the
  returned future when a matching PRACK arrives (200 OK to
  the PRACK is sent automatically). Unmatched PRACKs receive
  `481`; if no PRACK arrives within `64*T1`, the future
  fails with `TimeoutException` so the handler can clean up
  and return a final response. 4 new tests (263 across the
  workspace). ✅
- **Phase 30** — TCP loopback B2BUA integration test
  (`packages/sip_b2bua/test/b2bua_tcp_loopback_test.dart`).
  Spins up four real `TcpSipTransport` sockets on
  `127.0.0.1:0` — caller, B2BUA A-side, B2BUA B-side,
  callee — and walks an INVITE / 200 / ACK / BYE / 200
  exchange end-to-end across the bridge. Validates that
  bridging, stream framing, and the dialog plumbing all
  hold together over a connection-oriented transport.
  1 new test (264 across the workspace). ✅
- **Phase 31** — REGISTER persistence: a new
  `JsonFileLocationService` reference implementation of
  `LocationService` in `sip_registrar`. Loads from a JSON
  file on `open()`, persists every mutation atomically via
  `<path>.tmp` + rename so a crash mid-write cannot leave
  the on-disk store half written, and starts empty when the
  backing file is missing. Mutations are serialized via a
  small async mutex. Suitable as a single-process
  persistent backend; multi-process / clustered backends
  remain out of scope. 6 new tests (270 across the
  workspace). ✅
- **Phase 32** — Outbound flow recovery on keep-alive death
  (RFC 5626 §4.4.1). `StreamSipTransportBase` now exposes
  `dropConnection(Endpoint)` to tear down a presumed-dead
  pooled TCP/TLS connection so the next outbound send
  dials a fresh socket. A new `OutboundFlowRecovery` glue
  class in `sip_uac` listens to a `KeepAlivePinger`'s
  events and fires a user-supplied recovery callback once
  on reaching N consecutive failures; the recovery is
  re-armed only after a subsequent successful probe, so a
  dead flow cannot trigger a reconnect storm. 5 new tests
  (275 across the workspace). ✅
- **Phase 33** — TLS loopback B2BUA integration test:
  same end-to-end INVITE / 200 / ACK / BYE / 200 shape as
  the Phase 30 TCP test but over `TlsSipTransport` with a
  self-signed cert fixture, proving framing + handshake +
  bridging hold up under TLS. 1 new test (276 across the
  workspace). ✅
- **Phase 34** — Registrar example rewired to persistent
  storage: `packages/sip_registrar/example/registrar_server.dart`
  now opens a `JsonFileLocationService` (default path
  `bindings.json`, overridable third CLI arg), so a softphone
  registration survives process restart. Backed by a new
  end-to-end integration test that drives a REGISTER through
  `RegistrarRunner` + `JsonFileLocationService`, asserts the
  on-disk store materialised, then re-opens the file in a
  fresh service and recovers the same binding. 1 new test
  (277 across the workspace). ✅
- **Phase 35** — UAC convenience wiring: new
  `ManagedKeepAliveFlow` bundles `KeepAlivePinger` +
  `OutboundFlowRecovery` + the
  `transport.dropConnection(destination)` action behind a
  single `.start()` / `.stop()` lifecycle. Typed against
  `StreamSipTransportBase` so wiring it to UDP is a
  compile error. Exposes `flowDrops`, plus the underlying
  `pinger` and `recovery` for callers who want the
  per-event stream. 1 new test driven over a real
  loopback `TcpSipTransport` + silent peer + FakeScheduler
  Timer F (278 across the workspace). ✅
- **Phase 36** — WS loopback B2BUA integration test:
  same end-to-end INVITE / 200 / ACK / BYE / 200 shape as
  the Phase 30 (TCP) and Phase 33 (TLS) tests but over
  `WsSipTransport`, closing the per-transport B2BUA
  integration matrix for the connection-oriented protocols.
  1 new test (279 across the workspace). ✅
- **Phase 37** — WSS loopback B2BUA integration test:
  same end-to-end INVITE / 200 / ACK / BYE / 200 shape as
  Phases 30 / 33 / 36 but over `WssSipTransport` with the
  self-signed cert fixture; closes the connection-oriented
  B2BUA transport matrix. 1 new test (280 across the
  workspace). ✅
- **Phase 38** — Digest auth wired into the registrar
  example: `DigestChallenger` plugged into the example
  server (realm = served domain, optional `USERS_FILE` env
  var with `user:password` lines). New integration tests
  drive an unauth REGISTER → 401-with-nonce → re-REGISTER
  with `DigestResponder`-computed `Authorization` → 200 (+
  binding stored), plus a wrong-password REGISTER → 401
  with no binding written. 2 new tests (282 across the
  workspace). ✅
- **Phase 39** — UDP loopback B2BUA integration test:
  same end-to-end shape over real `UdpSipTransport`s,
  closing the full transport matrix (UDP / TCP / TLS / WS /
  WSS). 1 new test (283 across the workspace). ✅
- **Phase 40** — UAS-side counterpart to
  `ManagedKeepAliveFlow`: `InboundFlowWatchdog` (in
  `sip_uas`) watches `transport.incoming` per source,
  sweeps on a tick, and drops any pooled stream flow whose
  last inbound message is older than `idleTimeout` via
  `StreamSipTransportBase.dropConnection`. Hermetic tests
  use an injected clock + tick stream against a real
  `TcpSipTransport` loopback pair. 2 new tests (285 across
  the workspace). ✅
- **Phase 41** — Registrar example now optionally binds a
  TLS edge transport (TLS_PORT / TLS_CERT_FILE /
  TLS_KEY_FILE env vars), sharing the same Registrar +
  binding store with the UDP edge. New integration test
  drives REGISTER over a real `TlsSipTransport` loopback
  pair (using the self-signed cert fixture) and verifies
  the binding lands in the location service. 1 new test
  (286 across the workspace). ✅
- **Phase 42** — RFC 3263 §4.3 client-side failover:
  `FailoverSender` in `sip_uac` resolves a target URI to
  an ordered endpoint list (typically via `SipResolver`)
  and tries each endpoint in turn, skipping over 503
  responses and transport-level errors and returning the
  first usable final response. Non-INVITE only (OPTIONS /
  MESSAGE / REGISTER); INVITE failover with CANCEL is out
  of scope here. 4 new tests (290 across the workspace).
  ✅
- **Phase 43+** — INVITE-aware failover with CANCEL on
  retry, UAS-side digest qop=auth-int, RFC 6026
  invite-server-transaction longevity hardening. Pending.

Try the OPTIONS responder:

```powershell
cd packages/sip_transport
dart run example/options_responder.dart 5070
```

Try the stateless proxy:

```powershell
cd packages/sip_proxy
dart run example/stateless_proxy_server.dart 5060
```

Try the registrar:

```powershell
cd packages/sip_registrar
dart run example/registrar_server.dart 5060 sip.local
```
