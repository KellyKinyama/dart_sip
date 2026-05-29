import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sip_transaction/sip_transaction.dart';

/// Three event kinds the engine emits today. The set is closed —
/// per the rtpengine_dart contract, new event types are gated by a
/// new SSE endpoint (or a new top-level field), not by smuggling
/// unknown values into this stream.
enum RtpengineEventKind {
  legTimeout('leg.timeout'),
  callDeleted('call.deleted'),
  legPeerRelearn('leg.peer_relearn');

  const RtpengineEventKind(this.wireName);
  final String wireName;

  static RtpengineEventKind? fromWire(String s) {
    for (final e in values) {
      if (e.wireName == s) return e;
    }
    return null;
  }
}

/// One parsed SSE event from the engine. [id] is a ULID — opaque to
/// us but lexically sortable. [callId] is always present; [tag] is
/// present for leg-scoped events. Extra fields are stuffed into
/// [extras] so consumers can read additive engine fields without us
/// growing a typed accessor for each one.
@immutable
final class RtpengineEvent {
  const RtpengineEvent({
    required this.id,
    required this.kind,
    required this.callId,
    required this.timestamp,
    this.tag,
    this.peerAddress,
    this.silenceMs,
    this.thresholdMs,
    this.rejected,
    this.extras = const {},
  });

  /// ULID. Pass this verbatim as `Last-Event-ID` to resume.
  final String id;
  final RtpengineEventKind kind;
  final String callId;
  final DateTime timestamp;

  /// Leg tag for `leg.timeout` / `leg.peer_relearn`; null for
  /// `call.deleted`.
  final String? tag;

  /// Peer source address for `leg.peer_relearn` (or last known peer
  /// for `leg.timeout`).
  final String? peerAddress;

  /// Idle-detector inputs on `leg.timeout`.
  final int? silenceMs;
  final int? thresholdMs;

  /// `leg.peer_relearn` only: whether the relearn was rejected
  /// (peer didn't pass the consent / address-of-record check).
  final bool? rejected;

  /// All remaining top-level fields, for forward compatibility.
  final Map<String, Object?> extras;
}

/// Raised when the SSE framing itself is malformed — for example,
/// non-UTF8 bytes mid-event, or a `data:` payload that isn't valid
/// JSON. Per-event parse errors don't abort the stream; the parser
/// emits an [SseProtocolError] through [SseEventStream.errors] and
/// keeps reading.
final class SseProtocolError implements Exception {
  SseProtocolError(this.message, [this.cause]);
  final String message;
  final Object? cause;
  @override
  String toString() =>
      'SseProtocolError: $message'
      '${cause == null ? '' : ' (cause: $cause)'}';
}

/// Pluggable byte source. The HTTP implementation lives next door
/// in [HttpSseTransport]; tests inject [_FakeSseTransport]-shaped
/// callables that emit canned bytes.
abstract interface class SseByteSource {
  /// Open one logical SSE connection, honoring [lastEventId] when
  /// non-null (the transport must send `Last-Event-ID: <id>`).
  /// The returned stream completes when the engine closes the
  /// connection; the consumer ([SseEventStream]) is then expected
  /// to reconnect.
  Stream<List<int>> connect({String? lastEventId});

  Future<void> close();
}

/// Parses SSE framing (per the WHATWG eventsource spec subset that
/// rtpengine_dart actually uses: `id:`, `event:`, `data:`, comment
/// lines `:`, blank line dispatches). Bytes in, [RtpengineEvent]s
/// out. Heartbeats (`: ping`) are dropped silently; they exist
/// only so an intermediary doesn't kill an idle TCP connection.
final class _SseFrameParser {
  _SseFrameParser();

  final StringBuffer _data = StringBuffer();
  String? _eventName;
  String? _eventId;

  /// Last [_eventId] successfully dispatched. Exposed so the
  /// outer [SseEventStream] can resume cleanly after a reconnect.
  String? lastDispatchedId;

  /// Feed one decoded line (without trailing `\n`); returns a built
  /// event if this line completes one (blank line = dispatch).
  RtpengineEvent? feedLine(String line) {
    if (line.isEmpty) {
      return _dispatch();
    }
    if (line.startsWith(':')) {
      // Comment / heartbeat — drop.
      return null;
    }
    final colon = line.indexOf(':');
    final String field;
    String value;
    if (colon < 0) {
      field = line;
      value = '';
    } else {
      field = line.substring(0, colon);
      value = line.substring(colon + 1);
      if (value.startsWith(' ')) value = value.substring(1);
    }
    switch (field) {
      case 'event':
        _eventName = value;
      case 'id':
        _eventId = value;
      case 'data':
        if (_data.isNotEmpty) _data.write('\n');
        _data.write(value);
      case 'retry':
        // Ignored: rtpengine_dart doesn't use it, and the consumer
        // owns its own reconnect-backoff policy.
        break;
      default:
        // Unknown field — silently drop, per spec.
        break;
    }
    return null;
  }

  RtpengineEvent? _dispatch() {
    if (_data.isEmpty) {
      _resetBuffers();
      return null;
    }
    final dataStr = _data.toString();
    final id = _eventId ?? lastDispatchedId ?? '';
    final eventName = _eventName ?? 'message';
    _resetBuffers();

    final kind = RtpengineEventKind.fromWire(eventName);
    if (kind == null) {
      // Unknown event type — drop silently. The contract evolves
      // additively, so an older client should never crash on a
      // newer event name.
      return null;
    }

    Map<String, Object?> json;
    try {
      final decoded = jsonDecode(dataStr);
      if (decoded is! Map) {
        throw SseProtocolError('SSE data is not a JSON object');
      }
      json = decoded.cast<String, Object?>();
    } on FormatException catch (e) {
      throw SseProtocolError('SSE data is not valid JSON', e);
    }

    final ev = _eventFromJson(id: id, kind: kind, json: json);
    lastDispatchedId = id;
    return ev;
  }

  void _resetBuffers() {
    _data.clear();
    _eventName = null;
    _eventId = null;
  }
}

RtpengineEvent _eventFromJson({
  required String id,
  required RtpengineEventKind kind,
  required Map<String, Object?> json,
}) {
  final callId = json['callId'] as String?;
  if (callId == null) {
    throw SseProtocolError('SSE event missing callId');
  }
  final tsRaw = json['timestamp'];
  if (tsRaw is! String) {
    throw SseProtocolError('SSE event missing timestamp');
  }
  final DateTime ts;
  try {
    ts = DateTime.parse(tsRaw);
  } on FormatException catch (e) {
    throw SseProtocolError('SSE event timestamp not ISO-8601', e);
  }
  final consumed = <String>{
    'callId',
    'timestamp',
    'tag',
    'peerAddress',
    'silenceMs',
    'thresholdMs',
    'rejected',
  };
  final extras = <String, Object?>{};
  for (final entry in json.entries) {
    if (!consumed.contains(entry.key)) extras[entry.key] = entry.value;
  }
  return RtpengineEvent(
    id: id,
    kind: kind,
    callId: callId,
    timestamp: ts,
    tag: json['tag'] as String?,
    peerAddress: json['peerAddress'] as String?,
    silenceMs: (json['silenceMs'] as num?)?.toInt(),
    thresholdMs: (json['thresholdMs'] as num?)?.toInt(),
    rejected: json['rejected'] as bool?,
    extras: extras,
  );
}

/// Long-lived SSE consumer.
///
/// Owns one [SseByteSource], reconnects with backoff on disconnect,
/// resumes via `Last-Event-ID` from the parser's last dispatched id.
/// Per-event parse failures surface on [errors] but never close
/// [events]; transport failures trigger a reconnect.
final class SseEventStream {
  SseEventStream({
    required this.source,
    Scheduler scheduler = const SystemScheduler(),
    Duration initialBackoff = const Duration(milliseconds: 250),
    Duration maxBackoff = const Duration(seconds: 30),
    double backoffMultiplier = 2.0,
    String? initialLastEventId,
  }) : _scheduler = scheduler,
       _initialBackoff = initialBackoff,
       _maxBackoff = maxBackoff,
       _backoffMultiplier = backoffMultiplier,
       _parser = _SseFrameParser()..lastDispatchedId = initialLastEventId;

  final SseByteSource source;
  final Scheduler _scheduler;
  final Duration _initialBackoff;
  final Duration _maxBackoff;
  final double _backoffMultiplier;
  final _SseFrameParser _parser;
  final _events = StreamController<RtpengineEvent>.broadcast();
  final _errors = StreamController<SseProtocolError>.broadcast();
  bool _closed = false;
  Completer<void>? _reconnectGate;
  ScheduledTask? _reconnectTask;

  Stream<RtpengineEvent> get events => _events.stream;
  Stream<SseProtocolError> get errors => _errors.stream;

  /// Id of the most recently dispatched event, or null if none have
  /// been dispatched yet. Pass through [SseEventStream.new]'s
  /// `initialLastEventId` to persist across process restarts.
  String? get lastEventId => _parser.lastDispatchedId;

  /// Begin consuming. Returns a future that completes when [close]
  /// is called and the underlying source has been torn down.
  Future<void> run() async {
    var backoff = _initialBackoff;
    while (!_closed) {
      try {
        await _runOnce();
        // Engine cleanly closed; reset backoff and reconnect.
        backoff = _initialBackoff;
      } on Object catch (e) {
        if (_closed) break;
        _errors.add(SseProtocolError('transport error, reconnecting', e));
        await _sleep(backoff);
        backoff = _nextBackoff(backoff);
      }
    }
  }

  Future<void> close() async {
    _closed = true;
    _reconnectTask?.cancel();
    final gate = _reconnectGate;
    if (gate != null && !gate.isCompleted) gate.complete();
    await source.close();
    await _events.close();
    await _errors.close();
  }

  Future<void> _runOnce() async {
    final byteStream = source.connect(lastEventId: _parser.lastDispatchedId);
    final lineStream = byteStream
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    await for (final line in lineStream) {
      if (_closed) return;
      try {
        final ev = _parser.feedLine(line);
        if (ev != null) _events.add(ev);
      } on SseProtocolError catch (e) {
        _errors.add(e);
      }
    }
  }

  Duration _nextBackoff(Duration current) {
    final nextMs = (current.inMilliseconds * _backoffMultiplier).round();
    final capped = nextMs > _maxBackoff.inMilliseconds
        ? _maxBackoff.inMilliseconds
        : nextMs;
    return Duration(milliseconds: capped);
  }

  Future<void> _sleep(Duration d) {
    final c = Completer<void>();
    _reconnectGate = c;
    _reconnectTask = _scheduler.schedule(d, () {
      if (!c.isCompleted) c.complete();
    });
    return c.future;
  }
}

/// Helper: build an [SseByteSource] that feeds canned bytes. Used by
/// the unit tests in this package and exported so downstream
/// consumers can use the same trick.
final class FakeSseByteSource implements SseByteSource {
  FakeSseByteSource(this.connector);

  /// Per-connect builder. Each call must return a fresh stream;
  /// returning the same stream twice will throw on the second
  /// listen.
  final Stream<List<int>> Function({String? lastEventId}) connector;

  /// Every `lastEventId` value seen on a connect call, in order.
  /// Tests assert against this to verify resume behaviour.
  final List<String?> seenResumeIds = [];

  @override
  Stream<List<int>> connect({String? lastEventId}) {
    seenResumeIds.add(lastEventId);
    return connector(lastEventId: lastEventId);
  }

  @override
  Future<void> close() async {}
}

/// Helper to encode an event into SSE wire format. Useful for
/// building test fixtures.
Uint8List encodeSseEvent({
  required String id,
  required String event,
  required Map<String, Object?> data,
}) {
  final buf = StringBuffer()
    ..write('id: ')
    ..writeln(id)
    ..write('event: ')
    ..writeln(event)
    ..write('data: ')
    ..writeln(jsonEncode(data))
    ..writeln();
  return Uint8List.fromList(utf8.encode(buf.toString()));
}
