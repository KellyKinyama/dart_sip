/// RFC 3261 §17 / Appendix A timer constants.
///
/// `t1` is the only knob normally exposed to operators; the others
/// derive from it. Defaults are wire-spec defaults; transport-layer
/// implementations can override per-instance.
final class SipTimers {
  const SipTimers({
    this.t1 = const Duration(milliseconds: 500),
    this.t2 = const Duration(seconds: 4),
    this.t4 = const Duration(seconds: 5),
    this.reliableTransport = false,
  });

  /// RTT estimate (RFC 3261 §17.1.1.1).
  final Duration t1;

  /// Max retransmit interval for non-INVITE (§17.1.2.2 / §17.2.2).
  final Duration t2;

  /// Max duration a message will remain in the network (§17.2.1).
  final Duration t4;

  /// `true` for TCP/TLS/SCTP; suppresses retransmission timers and
  /// collapses Timer D/I/J/K to zero.
  final bool reliableTransport;

  /// Timer B / Timer F / Timer H = 64*T1.
  Duration get sixtyFourT1 => t1 * 64;

  /// Initial Timer A value (== T1).
  Duration get timerAInitial => t1;

  /// Initial Timer E value (== T1).
  Duration get timerEInitial => t1;

  /// Initial Timer G value (== T1).
  Duration get timerGInitial => t1;

  /// Timer D — 32s for UDP, 0 for reliable.
  Duration get timerD =>
      reliableTransport ? Duration.zero : const Duration(seconds: 32);

  /// Timer I — T4 for UDP, 0 for reliable.
  Duration get timerI => reliableTransport ? Duration.zero : t4;

  /// Timer J — 64*T1 for UDP, 0 for reliable.
  Duration get timerJ => reliableTransport ? Duration.zero : sixtyFourT1;

  /// Timer K — T4 for UDP, 0 for reliable.
  Duration get timerK => reliableTransport ? Duration.zero : t4;
}
