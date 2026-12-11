import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

/// A [Socket] that fails the ways real peers make it fail.
final class _FailingSocket extends Stream<Uint8List> implements Socket {
  _FailingSocket({this.addressGone = false, this.addThrows = false});

  /// Reading the remote address throws (closed while accepted).
  final bool addressGone;
  final bool addThrows;
  final _data = StreamController<Uint8List>();
  final _done = Completer<void>();
  var destroyed = false;

  /// The peer resets the connection: reported only on [done].
  void reset() => _done.completeError(
        const SocketException('Connection reset by peer'),
      );

  @override
  InternetAddress get remoteAddress => addressGone
      ? throw const SocketException('Socket has been closed')
      : InternetAddress('192.0.2.9');

  @override
  int get remotePort => 5061;

  @override
  Future<void> get done => _done.future;

  @override
  void add(List<int> data) {
    if (addThrows) throw StateError('StreamSink is closed');
  }

  @override
  void destroy() {
    destroyed = true;
    unawaited(_data.close());
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _data.stream.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A stream transport fed by [accept] and dialling [outbound].
final class _FakeStreamTransport extends StreamSipTransportBase {
  _FakeStreamTransport()
      : super(
          idleTimeout: const Duration(minutes: 1),
          maxMessageBytes: 1 << 16,
        );

  final accept = StreamController<Socket>();
  Socket? outbound;

  @override
  TransportProtocol get protocol => TransportProtocol.tls;

  @override
  Future<StreamServerHandle> bindServer() async => StreamServerHandle(
        address: InternetAddress.loopbackIPv4,
        port: 5061,
        connections: accept.stream,
        close: () async {},
      );

  @override
  Future<Socket> connectOutbound(InternetAddress address, int port) async =>
      outbound!;
}

/// Runs [body]; returns the errors nobody handled. Whatever the body
/// fails must be created inside it: Dart never delivers a future's error
/// across error-zone boundaries.
Future<List<Object>> _uncaught(Future<void> Function() body) async {
  final errors = <Object>[];
  final finished = Completer<void>();
  unawaited(runZonedGuarded(() async {
    await body();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    if (!finished.isCompleted) finished.complete();
  }, (e, _) {
    errors.add(e);
    if (!finished.isCompleted) finished.complete();
  }));
  await finished.future;
  return errors;
}

void main() {
  test('a peer gone while accepted is dropped, not fatal', () async {
    late _FailingSocket socket;
    late _FakeStreamTransport t;
    final errors = await _uncaught(() async {
      socket = _FailingSocket(addressGone: true);
      t = _FakeStreamTransport();
      await t.start();
      t.accept.add(socket);
    });
    expect(errors, isEmpty);
    expect(socket.destroyed, isTrue);
    expect(t.activeConnections, 0);
    await t.close();
  });

  test('a connection reset after a write is an event, not fatal', () async {
    late _FailingSocket socket;
    late _FakeStreamTransport t;
    final events = <TransportEvent>[];
    final errors = await _uncaught(() async {
      socket = _FailingSocket();
      t = _FakeStreamTransport();
      await t.start();
      t.events.listen(events.add);
      t.accept.add(socket);
      await Future<void>.delayed(Duration.zero);
      expect(t.activeConnections, 1);
      socket.reset();
    });
    expect(errors, isEmpty);
    expect(events.single, isA<TransportParseError>());
    expect(t.activeConnections, 0);
    expect(socket.destroyed, isTrue);
    await t.close();
  });

  test('a send on a closed socket fails the send only', () async {
    final t = _FakeStreamTransport()
      ..outbound = _FailingSocket(addThrows: true);
    await t.start();
    final to = Endpoint(
      address: InternetAddress('192.0.2.9'),
      port: 5061,
      protocol: TransportProtocol.tls,
    );
    await expectLater(t.send([1, 2, 3], to), throwsA(isA<TransportError>()));
    expect(t.activeConnections, 0);
    await t.close();
  });
}
