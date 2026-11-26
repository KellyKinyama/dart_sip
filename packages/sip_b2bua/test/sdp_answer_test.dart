import 'dart:convert';
import 'dart:typed_data';

import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:test/test.dart';

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));
String? _answer(String offer, String peer) {
  final a = sdpAnswerFromOffer(_b(offer), _b(peer));
  return a == null ? null : utf8.decode(a);
}

const _head =
    'v=0\r\no=x 1 1 IN IP4 192.0.2.1\r\ns=-\r\nc=IN IP4 192.0.2.1\r\n'
    't=0 0\r\n';

void main() {
  test('SRTP: keeps a key whose suite the peer offers, under its tag', () {
    const offer =
        '${_head}m=audio 4000 RTP/AVP 0\r\n'
        'a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:KEY80\r\n'
        'a=crypto:2 AES_CM_128_HMAC_SHA1_32 inline:KEY32\r\n';
    const peer =
        '${_head}m=audio 6000 RTP/SAVP 0\r\n'
        'a=crypto:7 AES_CM_128_HMAC_SHA1_32 inline:PEER\r\n';

    final answer = _answer(offer, peer)!;
    expect(answer, contains('m=audio 4000 RTP/SAVP 0\r\n'));
    expect(answer, contains('a=crypto:7 AES_CM_128_HMAC_SHA1_32 inline:KEY32'));
    expect(answer, isNot(contains('KEY80')));
  });

  test('SRTP the other side requires and we lack is no answer', () {
    const plain = '${_head}m=audio 4000 RTP/AVP 0\r\n';
    const secure =
        '${_head}m=audio 6000 RTP/SAVP 0\r\n'
        'a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:PEER\r\n';
    expect(_answer(plain, secure), isNull);
    expect(_answer(secure, plain), isNull);
  });

  test('optional SRTP the peer lacks falls back to plain RTP', () {
    const offer =
        '${_head}m=audio 4000 RTP/AVP 0\r\n'
        'a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:KEY\r\n';
    const peer = '${_head}m=audio 6000 RTP/AVP 0\r\n';
    expect(_answer(offer, peer), isNot(contains('a=crypto')));
  });

  test('disables media lines the peer lacks or disabled', () {
    const offer =
        '${_head}m=audio 4000 RTP/AVP 0\r\n'
        'm=video 4002 RTP/AVP 96\r\na=rtpmap:96 VP8/90000\r\n';
    const peer = '${_head}m=audio 6000 RTP/AVP 0\r\n';
    final answer = _answer(offer, peer)!;
    expect(answer, contains('m=audio 4000 RTP/AVP 0\r\n'));
    expect(answer, contains('m=video 0 RTP/AVP 96\r\n'));
    expect(answer, isNot(contains('VP8')));
  });
}
