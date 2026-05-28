import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:test/test.dart';

void main() {
  group('SipUri.parse', () {
    test('basic sip URI with user and port', () {
      final u = SipUri.parse('sip:alice@atlanta.example.com:5060');
      expect(u.scheme, 'sip');
      expect(u.user, 'alice');
      expect(u.password, isNull);
      expect(u.host, 'atlanta.example.com');
      expect(u.port, 5060);
      expect(u.params.isEmpty, isTrue);
      expect(u.headers, isEmpty);
    });

    test('user with password and uri-parameters', () {
      final u = SipUri.parse(
        'sips:bob:s3cret@biloxi.example.com;transport=tls;lr',
      );
      expect(u.scheme, 'sips');
      expect(u.user, 'bob');
      expect(u.password, 's3cret');
      expect(u.transport, 'tls');
      expect(u.isLooseRoute, isTrue);
    });

    test('IPv6 reference', () {
      final u = SipUri.parse('sip:carol@[2001:db8::1]:5061;maddr=ff02::1');
      expect(u.host, '2001:db8::1');
      expect(u.isIPv6, isTrue);
      expect(u.port, 5061);
      expect(u.params['maddr'], 'ff02::1');
    });

    test('URI headers', () {
      final u = SipUri.parse(
        'sip:dave@chicago.example.com?Subject=Hi&Priority=urgent',
      );
      expect(u.headers['subject'], 'Hi');
      expect(u.headers['priority'], 'urgent');
    });

    test('rejects unknown scheme and bad port', () {
      expect(() => SipUri.parse('http://x'), throwsA(isA<SipParseError>()));
      expect(() => SipUri.parse('sip:a@b:abc'), throwsA(isA<SipParseError>()));
    });

    test('round-trips through toString', () {
      const s = 'sip:alice@atlanta.example.com:5060;transport=udp';
      expect(SipUri.parse(s).toString(), s);
    });
  });

  group('NameAddr', () {
    test('name-addr with display name and tag', () {
      final a = NameAddr.parse(
        '"Alice" <sip:alice@atlanta.example.com>;tag=1928301774',
      );
      expect(a.displayName, 'Alice');
      expect(a.uri.user, 'alice');
      expect(a.tag, '1928301774');
      expect(a.hasAngleBrackets, isTrue);
    });

    test('bare addr-spec (params belong to URI)', () {
      final a = NameAddr.parse('sip:bob@biloxi.example.com;user=phone');
      expect(a.hasAngleBrackets, isFalse);
      expect(a.uri.params['user'], 'phone');
      expect(a.params.isEmpty, isTrue);
    });

    test('parseAll splits Contact list ignoring commas in quotes', () {
      final list = NameAddr.parseAll(
        '"Bob, Jr." <sip:bob@biloxi.example.com>;q=0.7, '
        '<sip:bob@mobile.example.com>;expires=3600',
      );
      expect(list, hasLength(2));
      expect(list[0].displayName, 'Bob, Jr.');
      expect(list[0].q, 0.7);
      expect(list[1].expires, 3600);
    });
  });

  group('ViaHeader', () {
    test('single Via with branch and rport flag', () {
      final v = ViaHeader.parseAll(
        'SIP/2.0/UDP pc33.atlanta.example.com:5060'
        ';branch=z9hG4bK776asdhds;rport',
      );
      expect(v, hasLength(1));
      expect(v.first.transport, 'UDP');
      expect(v.first.host, 'pc33.atlanta.example.com');
      expect(v.first.port, 5060);
      expect(v.first.branch, 'z9hG4bK776asdhds');
      expect(v.first.rportRequested, isTrue);
      expect(v.first.rport, isNull);
    });

    test('multiple Vias on one line', () {
      final v = ViaHeader.parseAll(
        'SIP/2.0/UDP bigbox3.site3.example.com;branch=z9hG4bK77ef4c2312983.1, '
        'SIP/2.0/UDP pc33.atlanta.example.com;branch=z9hG4bK776asdhds;received=192.0.2.1',
      );
      expect(v, hasLength(2));
      expect(v[1].received, '192.0.2.1');
    });

    test('IPv6 sent-by', () {
      final v = ViaHeader.parseAll(
        'SIP/2.0/TLS [2001:db8::1]:5061;branch=z9hG4bKabc',
      );
      expect(v.first.host, '2001:db8::1');
      expect(v.first.port, 5061);
      expect(v.first.transport, 'TLS');
    });
  });

  group('CSeqHeader', () {
    test('parses sequence + method', () {
      final c = CSeqHeader.parse('314159 INVITE');
      expect(c.sequence, 314159);
      expect(c.method, 'INVITE');
    });
  });

  group('AuthHeader', () {
    test('parses Digest credentials with quoted params', () {
      final a = AuthHeader.parse(
        'Digest username="alice", realm="atlanta.example.com", '
        'nonce="84a4cc6f3082121f32b42a2187831a9e", '
        'uri="sip:bob@biloxi.example.com", '
        'response="7587245234b3434cc3412213e5f113a5", '
        'algorithm=MD5, qop=auth, nc=00000001, cnonce="0a4f113b"',
      );
      expect(a.scheme, 'digest');
      expect(a.params['username'], 'alice');
      expect(a.params['realm'], 'atlanta.example.com');
      expect(a.params['algorithm'], 'MD5');
      expect(a.params['nc'], '00000001');
    });
  });

  group('SipMessage typed accessors', () {
    const wire =
        'INVITE sip:bob@biloxi.example.com SIP/2.0\r\n'
        'Via: SIP/2.0/UDP pc33.atlanta.example.com;branch=z9hG4bK776\r\n'
        'Max-Forwards: 70\r\n'
        'To: Bob <sip:bob@biloxi.example.com>\r\n'
        'From: Alice <sip:alice@atlanta.example.com>;tag=1928301774\r\n'
        'Call-ID: a84b4c76e66710\r\n'
        'CSeq: 314159 INVITE\r\n'
        'Contact: <sip:alice@pc33.atlanta.example.com>\r\n'
        'Content-Length: 0\r\n'
        '\r\n';

    test('parses From, To, CSeq, Via, Contact', () {
      final msg = const SipParser().parse(_bytes(wire));
      final from = msg.parseFrom();
      expect(from.uri.user, 'alice');
      expect(from.tag, '1928301774');
      expect(msg.parseTo().uri.user, 'bob');
      expect(msg.parseCSeq().sequence, 314159);
      expect(msg.parseCSeq().method, 'INVITE');
      expect(msg.parseVias().first.branch, 'z9hG4bK776');
      expect(msg.parseContacts().first.uri.host, 'pc33.atlanta.example.com');
      expect(msg.callId, 'a84b4c76e66710');
    });
  });
}

Uint8List _bytes(String s) => Uint8List.fromList(s.codeUnits);
