import 'dart:async';
import 'dart:io';

/// Watches a certificate chain file and matching private key on disk,
/// and emits a freshly built [SecurityContext] whenever either file's
/// mtime advances.
///
/// Designed for operator-driven cert rotation (LetsEncrypt renewals,
/// manual rollover) without restarting the SIP daemon. The emitted
/// context can be plugged into a freshly constructed [TlsSipTransport]
/// (or pushed to a TLS layer that supports per-listener context swap)
/// — `dart:io` does not expose a way to retrofit an already-bound
/// [SecureServerSocket] with a new context, so the "drain the old
/// listener" strategy lives one layer up.
///
/// Implementation notes:
///   * mtime polling, not `File.watch()`. Polling is portable, has
///     no platform-specific edge cases (Windows ReadDirectoryChangesW
///     coalescing, macOS rename semantics), and avoids missed events
///     when writers use rename-into-place — which is exactly how
///     `certbot` and similar tools install new pairs.
///   * Both files must be readable AND fully parseable before an
///     update is emitted. Half-written pairs (key updated, cert
///     pending) are skipped on this tick and retried on the next.
///   * Debounce window prevents the common "write key then write
///     cert" race from emitting twice.
///
/// The initial context (built at [start]) is emitted as the first
/// stream event. Errors during a rebuild are surfaced on [errors]
/// but never close the [updates] stream — the watcher keeps polling.
class CertWatcher {
  CertWatcher({
    required this.certPath,
    required this.keyPath,
    this.keyPassword,
    this.pollInterval = const Duration(seconds: 1),
    this.debounce = const Duration(milliseconds: 200),
  });

  final String certPath;
  final String keyPath;
  final String? keyPassword;

  /// How often to poll the file system for mtime changes. Lower
  /// values trade CPU for rollover latency.
  final Duration pollInterval;

  /// How long to wait after the *most recent* mtime change before
  /// rebuilding. Collapses multi-step writes (rename-into-place
  /// followed by a chmod, "write key then cert") into one update.
  final Duration debounce;

  final _updates = StreamController<SecurityContext>.broadcast();
  final _errors = StreamController<Object>.broadcast();

  /// Stream of fresh [SecurityContext]s. The first event is delivered
  /// from [start]; subsequent events fire whenever a mtime change is
  /// observed and the cert+key pair parses cleanly.
  Stream<SecurityContext> get updates => _updates.stream;

  /// Errors raised while rebuilding (e.g., malformed key, missing
  /// file mid-rollover). Informational — the watcher keeps polling.
  Stream<Object> get errors => _errors.stream;

  Timer? _poll;
  DateTime? _lastCertMtime;
  DateTime? _lastKeyMtime;
  DateTime? _changedAt;
  var _closed = false;

  /// Build the initial context and start polling. The returned
  /// future completes once the first context is on [updates].
  Future<SecurityContext> start() async {
    final ctx = _build();
    _lastCertMtime = File(certPath).lastModifiedSync();
    _lastKeyMtime = File(keyPath).lastModifiedSync();
    _updates.add(ctx);
    _poll = Timer.periodic(pollInterval, (_) => _tick());
    return ctx;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _poll?.cancel();
    _poll = null;
    await _updates.close();
    await _errors.close();
  }

  void _tick() {
    if (_closed) return;
    final DateTime certM;
    final DateTime keyM;
    try {
      certM = File(certPath).lastModifiedSync();
      keyM = File(keyPath).lastModifiedSync();
    } on FileSystemException catch (e) {
      // File missing mid-rollover. Retry next tick.
      _errors.add(e);
      return;
    }
    final changed = certM != _lastCertMtime || keyM != _lastKeyMtime;
    if (changed) {
      _lastCertMtime = certM;
      _lastKeyMtime = keyM;
      _changedAt = DateTime.now();
      return;
    }
    final since = _changedAt;
    if (since == null) return;
    if (DateTime.now().difference(since) < debounce) return;
    _changedAt = null;
    try {
      _updates.add(_build());
    } on Object catch (e) {
      _errors.add(e);
    }
  }

  SecurityContext _build() {
    final ctx = SecurityContext()..useCertificateChain(certPath);
    if (keyPassword != null) {
      ctx.usePrivateKey(keyPath, password: keyPassword);
    } else {
      ctx.usePrivateKey(keyPath);
    }
    return ctx;
  }
}
