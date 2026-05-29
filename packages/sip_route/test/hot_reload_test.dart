@Tags(['unit'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_route/sip_route.dart';
import 'package:test/test.dart';

const _parser = SipParser();

MessageContext _ctx({String method = 'INVITE'}) {
  final wire =
      '$method sip:bob@biloxi.example.com SIP/2.0\r\n'
      'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKhr01\r\n'
      'Max-Forwards: 70\r\n'
      'To: <sip:bob@biloxi.example.com>\r\n'
      'From: <sip:alice@atlanta.example.com>;tag=t\r\n'
      'Call-ID: hr-1\r\n'
      'CSeq: 1 $method\r\n'
      'Content-Length: 0\r\n\r\n';
  return MessageContext(
    request: _parser.parse(Uint8List.fromList(wire.codeUnits)) as SipRequest,
  );
}

void main() {
  group('EngineHolder', () {
    test('current returns the initial engine', () {
      final h = EngineHolder(Engine(RuleSet(const [])));
      expect(h.current.evaluate(_ctx()), isEmpty);
    });

    test('replace swaps atomically and notifies onSwap', () async {
      final h = EngineHolder(Engine(RuleSet(const [])));
      final swapped = <EngineSwap>[];
      final sub = h.onSwap.listen(swapped.add);

      final next = Engine(
        RuleSet([
          Rule(
            predicate: Pred.always,
            actions: [ForwardSpec.literal('next', port: 5060)],
          ),
        ]),
      );
      h.replace(next);
      // Microtask drain so the broadcast event reaches listeners.
      await Future<void>.delayed(Duration.zero);

      expect(h.current, same(next));
      expect(swapped, hasLength(1));
      expect(swapped.single.current, same(next));
      expect(swapped.single.previous, isNot(same(next)));

      await sub.cancel();
      await h.close();
    });

    test('provider() always returns the latest engine', () {
      final h = EngineHolder(Engine(RuleSet(const [])));
      final p = h.provider;
      expect(p(), same(h.current));
      final e2 = Engine(RuleSet(const []));
      h.replace(e2);
      expect(p(), same(e2));
    });
  });

  group('ScriptHotLoader', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('sip_route_hl_');
    });

    tearDown(() async {
      if (tmp.existsSync()) {
        try {
          await tmp.delete(recursive: true);
        } on FileSystemException {
          // Windows watcher may still hold handles; ignore in cleanup.
        }
      }
    });

    test('manual loader: initial parse, reloadNow swaps engine', () async {
      final f = File('${tmp.path}/routes.cfg');
      await f.writeAsString('default { forward("a", 5060); }');
      final loader = await ScriptHotLoader.manual(f.path);
      addTearDown(loader.close);

      final out1 =
          loader.holder.current.evaluate(_ctx()).single as ForwardAction;
      expect(out1.host, 'a');

      await f.writeAsString('default { forward("b", 5061); }');
      await loader.reloadNow();
      final out2 =
          loader.holder.current.evaluate(_ctx()).single as ForwardAction;
      expect(out2.host, 'b');
      expect(out2.port, 5061);
    });

    test('reload failure leaves old engine in force and emits error', () async {
      final f = File('${tmp.path}/routes.cfg');
      await f.writeAsString('default { forward("a", 5060); }');
      final loader = await ScriptHotLoader.manual(f.path);
      addTearDown(loader.close);

      final errors = <ReloadError>[];
      final sub = loader.errors.listen(errors.add);

      await f.writeAsString('this is not a valid route script {');
      await loader.reloadNow();
      // Drain microtask so the broadcast listener observes the event.
      await Future<void>.delayed(Duration.zero);

      // Engine unchanged.
      final out =
          loader.holder.current.evaluate(_ctx()).single as ForwardAction;
      expect(out.host, 'a');
      expect(errors, hasLength(1));
      expect(errors.single.error, isA<ScriptError>());

      await sub.cancel();
    });

    test('watch picks up file changes and swaps', () async {
      final f = File('${tmp.path}/routes.cfg');
      await f.writeAsString('default { forward("a", 5060); }');
      final loader = await ScriptHotLoader.watch(
        f.path,
        debounce: const Duration(milliseconds: 20),
      );
      addTearDown(loader.close);

      final swaps = <EngineSwap>[];
      final sub = loader.holder.onSwap.listen(swaps.add);

      await f.writeAsString('default { forward("b", 5061); }');

      // Poll until the watcher has had a chance to fire (up to 2s).
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (swaps.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }

      expect(swaps, isNotEmpty, reason: 'file watcher should have fired');
      final out =
          loader.holder.current.evaluate(_ctx()).single as ForwardAction;
      expect(out.host, 'b');
      expect(out.port, 5061);

      await sub.cancel();
    }, tags: ['loopback']);
  });
}
