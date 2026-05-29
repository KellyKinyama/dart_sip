import 'dart:io';

import 'package:meta/meta.dart';

/// A CIDR (Classless Inter-Domain Routing) network range that can be
/// tested against an [InternetAddress].
///
/// Supports IPv4 (`a.b.c.d/n`, `0 <= n <= 32`) and IPv6
/// (`xxxx:...::/n`, `0 <= n <= 128`). The network bytes are
/// pre-masked at parse time so [contains] is a cheap byte compare.
@immutable
final class CidrRange {
  CidrRange._(this._bytes, this._prefix, this.isIPv4);

  /// Parse a CIDR literal. Throws [FormatException] on malformed input.
  factory CidrRange.parse(String text) {
    final slash = text.indexOf('/');
    if (slash < 0 || slash == text.length - 1) {
      throw FormatException('CIDR must be "address/prefix": $text');
    }
    final addrPart = text.substring(0, slash);
    final prefixPart = text.substring(slash + 1);
    final prefix = int.tryParse(prefixPart);
    if (prefix == null || prefix < 0) {
      throw FormatException('invalid prefix in CIDR: $text');
    }
    final InternetAddress addr;
    try {
      addr = InternetAddress(addrPart);
    } on ArgumentError {
      throw FormatException('invalid address in CIDR: $text');
    }
    final isV4 = addr.type == InternetAddressType.IPv4;
    final maxPrefix = isV4 ? 32 : 128;
    if (prefix > maxPrefix) {
      throw FormatException('prefix > $maxPrefix in CIDR: $text');
    }
    final bytes = _mask(addr.rawAddress, prefix);
    return CidrRange._(bytes, prefix, isV4);
  }

  final List<int> _bytes;
  final int _prefix;
  final bool isIPv4;

  /// `true` iff [address] falls inside this range. Mismatched family
  /// (IPv4 range vs IPv6 address or vice-versa) returns `false`.
  bool contains(InternetAddress address) {
    final v4 = address.type == InternetAddressType.IPv4;
    if (v4 != isIPv4) return false;
    final raw = address.rawAddress;
    if (raw.length != _bytes.length) return false;
    final fullBytes = _prefix ~/ 8;
    for (var i = 0; i < fullBytes; i++) {
      if (raw[i] != _bytes[i]) return false;
    }
    final remaining = _prefix - fullBytes * 8;
    if (remaining == 0) return true;
    final mask = (0xFF << (8 - remaining)) & 0xFF;
    return (raw[fullBytes] & mask) == (_bytes[fullBytes] & mask);
  }

  static List<int> _mask(List<int> raw, int prefix) {
    final out = List<int>.from(raw);
    final fullBytes = prefix ~/ 8;
    final remaining = prefix - fullBytes * 8;
    for (var i = fullBytes + (remaining == 0 ? 0 : 1); i < out.length; i++) {
      out[i] = 0;
    }
    if (remaining != 0 && fullBytes < out.length) {
      final mask = (0xFF << (8 - remaining)) & 0xFF;
      out[fullBytes] = out[fullBytes] & mask;
    }
    return out;
  }

  @override
  String toString() => 'CidrRange(/$_prefix, ${isIPv4 ? "v4" : "v6"})';
}
