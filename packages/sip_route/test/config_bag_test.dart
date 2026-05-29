@Tags(['unit'])
library;

import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_route/sip_route.dart';
import 'package:test/test.dart';

const _parser = SipParser();

MessageContext _ctx() {
  const wire =
      'INVITE sip:bob@biloxi.example.com SIP/2.0\r\n'
      'Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKsc01\r\n'
      'Max-Forwards: 70\r\n'
      'To: <sip:bob@biloxi.example.com>\r\n'
      'From: Alice <sip:a@atlanta.example.com>;tag=t1\r\n'
      'Call-ID: cfg-1\r\n'
      'CSeq: 1 INVITE\r\n'
      'Content-Length: 0\r\n\r\n';
  return MessageContext(
    request: _parser.parse(Uint8List.fromList(wire.codeUnits)) as SipRequest,
  );
}

void main() {
  group('ConfigBag', () {
    test('set / get / remove round-trip', () {
      final bag = ConfigBag({'mode': 'prod'});
      expect(bag['mode'], 'prod');
      bag.set('mode', 'staging');
      expect(bag['mode'], 'staging');
      bag.remove('mode');
      expect(bag['mode'], isNull);
    });

    test(r'engineExtraResolvers exposes $cfg(name) to templates', () {
      final bag = ConfigBag({'edge': 'edge1.example'});
      const script = r'default { forward("$cfg(edge)", 5060); }';
      final rs = RouteScript.parse(
        script,
        extraVarNames: ConfigBag.scriptExtraVarNames,
      );
      final eng = Engine(rs, extraResolvers: bag.engineExtraResolvers);
      final out = eng.evaluate(_ctx()).single as ForwardAction;
      expect(out.host, 'edge1.example');
    });

    test('config mutation is visible on next evaluate without re-parse', () {
      final bag = ConfigBag({'edge': 'a.example'});
      final rs = RouteScript.parse(
        r'default { forward("$cfg(edge)", 5060); }',
        extraVarNames: ConfigBag.scriptExtraVarNames,
      );
      final eng = Engine(rs, extraResolvers: bag.engineExtraResolvers);
      expect((eng.evaluate(_ctx()).single as ForwardAction).host, 'a.example');
      bag.set('edge', 'b.example');
      expect((eng.evaluate(_ctx()).single as ForwardAction).host, 'b.example');
    });

    test('missing key renders as empty string in template', () {
      final bag = ConfigBag();
      final rs = RouteScript.parse(
        r'default { set_header("X-Edge", "$cfg(absent)"); }',
        extraVarNames: ConfigBag.scriptExtraVarNames,
      );
      final eng = Engine(rs, extraResolvers: bag.engineExtraResolvers);
      final out = eng.evaluate(_ctx()).single as SetHeaderAction;
      expect(out.value, '');
    });

    test('changes stream emits on every effective mutation', () async {
      final bag = ConfigBag({'k': '1'});
      final events = <ConfigChange>[];
      final sub = bag.changes.listen(events.add);
      bag.set('k', '1'); // no-op (same value)
      bag.set('k', '2');
      bag.set('m', 'new');
      bag.remove('k');
      bag.remove('absent'); // no-op
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      await bag.close();
      expect(events.map((e) => e.name).toList(), ['k', 'm', 'k']);
      expect(events.last.current, isNull);
    });
  });
}
