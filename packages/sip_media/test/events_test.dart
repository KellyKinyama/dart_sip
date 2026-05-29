import 'dart:async';
import 'dart:typed_data';

import 'package:sip_media/sip_media.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:test/test.dart';

/// Test helper: an [SseByteSource] backed by an explicit list of
/// per-connect [StreamController]s. The Nth connect surfaces the Nth
/// controller. Tests own the controllers and decide when to add bytes
/// and when to close them. Anything past the list keeps an empty,
/// open stream (never closes naturally), which prevents the
/// [SseEventStream.run] loop from spinning into a hot reconnect.
final class _ScriptedSseSource implements SseByteSource {
  _ScriptedSseSource(this.connects);

  final List<StreamController<List<int>>> connects;
  final List<String?> resumeIds = [];
  int _next = 0;
  StreamController<List<int>>? _idleTail;

  @override
  Stream<List<int>> connect({String? lastEventId}) {
    resumeIds.add(lastEventId);
    if (_next < connects.length) {
      return connects[_next++].stream;
    }
    final tail = StreamController<List<int>>();
    _idleTail = tail;
    return tail.stream;
  }

  @override
  Future<void> close() async {
    for (final c in connects) {
      if (!c.isClosed) await c.close();
    }
    final tail = _idleTail;
    if (tail != null && !tail.isClosed) await tail.close();
  }
}

Uint8List _heartbeat() => Uint8List.fromList(': ping\n\n'.codeUnits);

void main() {
  group('SseEventStream parser', () {
    test('parses a single call.deleted event', () async {
      final c = StreamController<List<int>>();
      final source = _ScriptedSseSource([c]);
      final sse = SseEventStream(
        source: source,
        scheduler: const _ImmediateScheduler(),
      );
      addTearDown(sse.close);

      unawaited(sse.run());
      c.add(
        encodeSseEvent(
          id: '01HX000000000000000000ABCD',
          event: 'call.deleted',
          data: {'callId': 'call-1', 'timestamp': '2026-05-29T10:00:00.000Z'},
        ),
      );
      final ev = await sse.events.first.timeout(const Duration(seconds: 2));

      expect(ev.kind, RtpengineEventKind.callDeleted);
      expect(ev.callId, 'call-1');
      expect(ev.id, '01HX000000000000000000ABCD');
      expect(ev.tag, isNull);
      expect(
        ev.timestamp.toUtc().millisecondsSinceEpoch,
        DateTime.utc(2026, 5, 29, 10).millisecondsSinceEpoch,
      );
    });

    test('parses leg.timeout with silenceMs/thresholdMs', () async {
      final c = StreamController<List<int>>();
      final source = _ScriptedSseSource([c]);
      final sse = SseEventStream(
        source: source,
        scheduler: const _ImmediateScheduler(),
      );
      addTearDown(sse.close);

      unawaited(sse.run());
      c.add(
        encodeSseEvent(
          id: '01HX000000000000000000ABCE',
          event: 'leg.timeout',
          data: {
            'callId': 'call-1',
            'tag': 'caller',
            'timestamp': '2026-05-29T10:00:01.000Z',
            'silenceMs': 5200,
            'thresholdMs': 5000,
          },
        ),
      );
      final ev = await sse.events.first.timeout(const Duration(seconds: 2));

      expect(ev.kind, RtpengineEventKind.legTimeout);
      expect(ev.tag, 'caller');
      expect(ev.silenceMs, 5200);
      expect(ev.thresholdMs, 5000);
    });

    test('parses leg.peer_relearn with rejected', () async {
      final c = StreamController<List<int>>();
      final source = _ScriptedSseSource([c]);
      final sse = SseEventStream(
        source: source,
        scheduler: const _ImmediateScheduler(),
      );
      addTearDown(sse.close);

      unawaited(sse.run());
      c.add(
        encodeSseEvent(
          id: '01HX000000000000000000ABCF',
          event: 'leg.peer_relearn',
          data: {
            'callId': 'call-1',
            'tag': 'caller',
            'timestamp': '2026-05-29T10:00:02.000Z',
            'peerAddress': '203.0.113.7:40000',
            'rejected': true,
          },
        ),
      );
      final ev = await sse.events.first.timeout(const Duration(seconds: 2));

      expect(ev.kind, RtpengineEventKind.legPeerRelearn);
      expect(ev.peerAddress, '203.0.113.7:40000');
      expect(ev.rejected, isTrue);
    });

    test('heartbeats are dropped', () async {
      final c = StreamController<List<int>>();
      final source = _ScriptedSseSource([c]);
      final sse = SseEventStream(
        source: source,
        scheduler: const _ImmediateScheduler(),
      );
      addTearDown(sse.close);

      unawaited(sse.run());
      c.add(_heartbeat());
      c.add(_heartbeat());
      c.add(
        encodeSseEvent(
          id: 'A',
          event: 'call.deleted',
          data: {'callId': 'c1', 'timestamp': '2026-05-29T10:00:00.000Z'},
        ),
      );
      final ev = await sse.events.first.timeout(const Duration(seconds: 2));
      expect(ev.id, 'A');
    });

    test('unknown event kind is silently dropped', () async {
      final c = StreamController<List<int>>();
      final source = _ScriptedSseSource([c]);
      final sse = SseEventStream(
        source: source,
        scheduler: const _ImmediateScheduler(),
      );
      addTearDown(sse.close);

      unawaited(sse.run());
      c.add(
        encodeSseEvent(
          id: 'A',
          event: 'leg.future_unknown',
          data: {'callId': 'c1', 'timestamp': '2026-05-29T10:00:00.000Z'},
        ),
      );
      c.add(
        encodeSseEvent(
          id: 'B',
          event: 'call.deleted',
          data: {'callId': 'c1', 'timestamp': '2026-05-29T10:00:01.000Z'},
        ),
      );
      final ev = await sse.events.first.timeout(const Duration(seconds: 2));
      expect(ev.id, 'B');
    });

    test('malformed JSON surfaces on errors but stream continues', () async {
      final c = StreamController<List<int>>();
      final source = _ScriptedSseSource([c]);
      final sse = SseEventStream(
        source: source,
        scheduler: const _ImmediateScheduler(),
      );
      addTearDown(sse.close);

      unawaited(sse.run());
      c.add('id: A\nevent: call.deleted\ndata: {not json\n\n'.codeUnits);
      c.add(
        encodeSseEvent(
          id: 'B',
          event: 'call.deleted',
          data: {'callId': 'c1', 'timestamp': '2026-05-29T10:00:00.000Z'},
        ),
      );

      final err = await sse.errors.first.timeout(const Duration(seconds: 2));
      final ev = await sse.events.first.timeout(const Duration(seconds: 2));
      expect(err.toString(), contains('not valid JSON'));
      expect(ev.id, 'B');
    });

    test('extras carries unknown additive fields', () async {
      final c = StreamController<List<int>>();
      final source = _ScriptedSseSource([c]);
      final sse = SseEventStream(
        source: source,
        scheduler: const _ImmediateScheduler(),
      );
      addTearDown(sse.close);

      unawaited(sse.run());
      c.add(
        encodeSseEvent(
          id: 'A',
          event: 'call.deleted',
          data: {
            'callId': 'c1',
            'timestamp': '2026-05-29T10:00:00.000Z',
            'futureField': 42,
          },
        ),
      );
      final ev = await sse.events.first.timeout(const Duration(seconds: 2));
      expect(ev.extras['futureField'], 42);
    });

    test('lastEventId is sent on reconnect', () async {
      final first = StreamController<List<int>>();
      final second = StreamController<List<int>>();
      final source = _ScriptedSseSource([first, second]);
      final sse = SseEventStream(
        source: source,
        scheduler: const _ImmediateScheduler(),
      );
      addTearDown(sse.close);

      unawaited(sse.run());
      first.add(
        encodeSseEvent(
          id: 'first',
          event: 'call.deleted',
          data: {'callId': 'c1', 'timestamp': '2026-05-29T10:00:00.000Z'},
        ),
      );
      final ev = await sse.events.first.timeout(const Duration(seconds: 2));
      expect(ev.id, 'first');

      await first.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(source.resumeIds.length, greaterThanOrEqualTo(2));
      expect(source.resumeIds[0], isNull);
      expect(source.resumeIds[1], 'first');
    });

    test('initialLastEventId is sent on the very first connect', () async {
      final c = StreamController<List<int>>();
      final source = _ScriptedSseSource([c]);
      final sse = SseEventStream(
        source: source,
        scheduler: const _ImmediateScheduler(),
        initialLastEventId: 'persisted-id',
      );
      addTearDown(sse.close);

      unawaited(sse.run());
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(source.resumeIds, isNotEmpty);
      expect(source.resumeIds.first, 'persisted-id');
    });
  });
}

final class _ImmediateScheduler implements Scheduler {
  const _ImmediateScheduler();

  @override
  ScheduledTask schedule(Duration delay, void Function() callback) {
    scheduleMicrotask(callback);
    return _NoopTask();
  }
}

final class _NoopTask implements ScheduledTask {
  @override
  void cancel() {}

  @override
  bool get isCancelled => true;
}
