import 'dart:async';
import 'dart:io';

import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

/// A socket the client already closed: what `HttpServer` sometimes gets
/// from a scanner that hangs up right after the TLS handshake.
final class _ClosedSocket implements Socket {
  var destroyed = false;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  bool setOption(SocketOption option, bool enabled) =>
      throw const SocketException('Socket has been closed');

  @override
  void destroy() => destroyed = true;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

final class _FakeServerSocket extends Stream<Socket> implements ServerSocket {
  final sockets = StreamController<Socket>();

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      sockets.stream.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 1;

  @override
  Future<ServerSocket> close() async {
    await sockets.close();
    return this;
  }
}

void main() {
  test('drops sockets closed before HttpServer sets TCP_NODELAY', () async {
    final fake = _FakeServerSocket();
    final guarded = GuardedServerSocket.plain(fake);
    final server = HttpServer.listenOn(guarded)..listen((_) {});
    final closed = _ClosedSocket();

    // Unguarded, HttpServer's setOption call throws here, uncaught, and
    // the test (like the PBX process) fails.
    fake.sockets.add(closed);
    await Future<void>.delayed(Duration.zero);

    expect(guarded.dropped, 1);
    expect(closed.destroyed, isTrue);
    await server.close();
    await fake.close();
  });

  test('serves requests and frees its port on close', () async {
    final server = await bindGuardedHttpServer(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    server.listen((r) {
      r.response.write('ok');
      unawaited(r.response.close());
    });

    final client = HttpClient();
    final res = await (await client.get('127.0.0.1', port, '/')).close();
    expect(await res.transform(const SystemEncoding().decoder).join(), 'ok');
    client.close(force: true);

    await server.close(force: true);
    final again = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    await again.close();
  });
}
