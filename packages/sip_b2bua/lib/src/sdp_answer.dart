import 'dart:convert';
import 'dart:typed_data';

/// Turns the session description [offer] into an answer to [peerOffer],
/// for connecting two parties that both made offers (call pickup: the
/// ringing caller's INVITE and the picker's INVITE).
///
/// Per media line (by position): only formats both sides offered stay,
/// with [offer]'s payload type numbers (each side receives on its own
/// numbers), ordered by [peerOffer]'s preference (or [offer]'s with
/// [keepOfferOrder]), and the transport
/// profile is [peerOffer]'s. With SDES-SRTP the first [offer] key whose
/// suite [peerOffer] also offers is kept, under the peer's tag for that
/// suite. Lines [peerOffer] disabled or lacks are disabled (port 0).
///
/// Returns `null` when no audio or video line has a common codec, or SRTP
/// can't be matched (one side requires it and the other has no usable
/// key).
Uint8List? sdpAnswerFromOffer(
  Uint8List offer,
  Uint8List peerOffer, {
  bool keepOfferOrder = false,
}) {
  final mine = _Sdp.parse(utf8.decode(offer, allowMalformed: true));
  final theirs = _Sdp.parse(utf8.decode(peerOffer, allowMalformed: true));
  var usable = false;
  final out = StringBuffer();
  for (final l in mine.session) {
    out.write('$l\r\n');
  }
  for (var i = 0; i < mine.media.length; i++) {
    final m = mine.media[i];
    final p = i < theirs.media.length ? theirs.media[i] : null;
    final lines = p == null || p.port == 0 || p.kind != m.kind || m.port == 0
        ? null
        : _answerMedia(m, p, keepOfferOrder: keepOfferOrder);
    if (lines == null) {
      out.write('m=${m.kind} 0 ${p?.proto ?? m.proto} ${m.formats.first}\r\n');
      continue;
    }
    usable = true;
    for (final l in lines) {
      out.write('$l\r\n');
    }
  }
  return usable ? Uint8List.fromList(utf8.encode(out.toString())) : null;
}

List<String>? _answerMedia(_Media m, _Media p, {required bool keepOfferOrder}) {
  final theirKeys = [for (final f in p.formats) p.codecKey(f)];
  final common = [
    for (final f in m.formats)
      if (theirKeys.contains(m.codecKey(f))) f,
  ];
  if (!keepOfferOrder) {
    common.sort(
      (a, b) => theirKeys
          .indexOf(m.codecKey(a))
          .compareTo(theirKeys.indexOf(m.codecKey(b))),
    );
  }
  if (common.every((f) => m.codecKey(f) == 'telephone-event/8000')) {
    return null;
  }

  String? crypto;
  final theirCrypto = p.crypto;
  final myCrypto = m.crypto;
  if (theirCrypto.isNotEmpty) {
    for (final c in myCrypto) {
      final suite = _cryptoSuite(c);
      final peer = theirCrypto.where((t) => _cryptoSuite(t) == suite);
      if (peer.isNotEmpty) {
        crypto = c.replaceFirst(
          RegExp(r'^a=crypto:\d+'),
          'a=crypto:${_cryptoTag(peer.first)}',
        );
        break;
      }
    }
    if (crypto == null && p.proto.contains('SAVP')) return null;
  } else if (m.proto.contains('SAVP')) {
    return null;
  }

  final kept = common.toSet();
  final out = ['m=${m.kind} ${m.port} ${p.proto} ${common.join(' ')}'];
  for (final l in m.attributes) {
    if (l.startsWith('a=crypto:')) continue;
    final fmt = RegExp(r'^a=(?:rtpmap|fmtp|rtcp-fb):(\S+)').firstMatch(l);
    if (fmt != null && fmt[1] != '*' && !kept.contains(fmt[1])) continue;
    out.add(l);
  }
  if (crypto != null) out.add(crypto);
  return out;
}

String _cryptoTag(String line) =>
    RegExp(r'^a=crypto:(\d+)').firstMatch(line)![1]!;

String? _cryptoSuite(String line) =>
    RegExp(r'^a=crypto:\d+\s+(\S+)').firstMatch(line)?[1];

final class _Sdp {
  _Sdp(this.session, this.media);

  factory _Sdp.parse(String text) {
    final session = <String>[];
    final media = <_Media>[];
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trimRight();
      if (line.isEmpty) continue;
      if (line.startsWith('m=')) {
        final parts = line.substring(2).split(RegExp(r'\s+'));
        media.add(
          _Media(
            parts[0],
            int.tryParse(parts.length > 1 ? parts[1] : '') ?? 0,
            parts.length > 2 ? parts[2] : 'RTP/AVP',
            parts.length > 3 ? parts.sublist(3) : const ['0'],
          ),
        );
      } else if (media.isEmpty) {
        session.add(line);
      } else {
        media.last.attributes.add(line);
      }
    }
    return _Sdp(session, media);
  }

  final List<String> session;
  final List<_Media> media;
}

final class _Media {
  _Media(this.kind, this.port, this.proto, this.formats);

  final String kind;
  final int port;
  final String proto;
  final List<String> formats;

  /// Every line after `m=` (`c=`, `b=`, `a=`).
  final List<String> attributes = [];

  List<String> get crypto => [
    for (final l in attributes)
      if (l.startsWith('a=crypto:')) l,
  ];

  /// `encoding/clock` from the rtpmap, or the RFC 3551 static mapping.
  String codecKey(String format) {
    for (final l in attributes) {
      final m = RegExp(r'^a=rtpmap:(\S+)\s+([^/\s]+)/(\d+)').firstMatch(l);
      if (m != null && m[1] == format) {
        return '${m[2]!.toLowerCase()}/${m[3]}';
      }
    }
    return _static[format] ?? 'pt$format';
  }

  static const _static = {
    '0': 'pcmu/8000',
    '3': 'gsm/8000',
    '4': 'g723/8000',
    '8': 'pcma/8000',
    '9': 'g722/8000',
    '13': 'cn/8000',
    '18': 'g729/8000',
  };
}
