/// Deterministic virtual SIP network for tests (ROADMAP T5).
///
/// Pair a [VirtualNetwork] with the [Scheduler] from `sip_transaction`
/// (use `FakeScheduler` in tests, `SystemScheduler` for ad-hoc demos)
/// and bind any number of [VirtualSipTransport] endpoints to it. Every
/// `send()` is routed through the network, which applies the active
/// [NetworkPolicy] (loss / duplication / per-packet latency / MTU drop)
/// and schedules delivery via the shared scheduler — so virtual time
/// drives both transaction timers and packet arrival, with no real
/// sockets and no flake.
library;

export 'src/network.dart';
export 'src/policy.dart';
export 'src/transport.dart';
export 'src/fake_scheduler.dart';
