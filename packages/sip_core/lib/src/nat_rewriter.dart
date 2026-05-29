import 'headers/address.dart';
import 'headers/via.dart';
import 'params.dart';
import 'uri.dart';

/// RFC 3581 + nathelper-style request rewriting helpers.
///
/// The proxy / registrar / B2BUA layer owns the actual message
/// mutation; these helpers are pure value-in / value-out so they can
/// be tested without booting a transport. None of them allocate
/// network resources.
final class NatRewriter {
  const NatRewriter._();

  /// RFC 3581 §4: when handling a request whose top Via carries
  /// `;rport` (valueless) or whose `sent-by` host doesn't match the
  /// packet source, stamp `received=<sourceHost>` and
  /// `rport=<sourcePort>`.
  ///
  /// Returns a new [ViaHeader]. Idempotent — calling twice with the
  /// same source is a no-op after the first call.
  static ViaHeader applyRportReceived(
    ViaHeader via, {
    required String sourceHost,
    required int sourcePort,
  }) {
    final needReceived = _shouldStampReceived(via, sourceHost);
    final needRport =
        via.rportRequested || (via.rport != null && via.rport != sourcePort);
    if (!needReceived && !needRport) return via;

    final entries = <MapEntry<String, String?>>[];
    var sawReceived = false;
    var sawRport = false;
    for (final e in via.params.entries) {
      switch (e.key) {
        case 'received':
          sawReceived = true;
          entries.add(MapEntry('received', sourceHost));
        case 'rport':
          sawRport = true;
          entries.add(MapEntry('rport', '$sourcePort'));
        default:
          entries.add(e);
      }
    }
    if (needReceived && !sawReceived) {
      entries.add(MapEntry('received', sourceHost));
    }
    if (needRport && !sawRport) {
      entries.add(MapEntry('rport', '$sourcePort'));
    }
    return ViaHeader(
      protocolName: via.protocolName,
      protocolVersion: via.protocolVersion,
      transport: via.transport,
      host: via.host,
      port: via.port,
      params: SipParams.fromEntries(entries),
    );
  }

  static bool _shouldStampReceived(ViaHeader via, String sourceHost) {
    // Strip IPv6 brackets if present in either side for comparison.
    final viaHost = _stripBrackets(via.host).toLowerCase();
    final src = _stripBrackets(sourceHost).toLowerCase();
    if (viaHost == src) return false;
    return true;
  }

  /// Rewrite a Contact URI so it points at the observed source
  /// (`sourceHost:sourcePort`) rather than the address the peer
  /// claims it's reachable on. This is the classic NAT-helper
  /// patch — when a UAC behind NAT registers `<sip:alice@10.0.0.5>`
  /// the registrar must instead store `<sip:alice@PUBLIC:RANDOM>`
  /// so the routed INVITE actually traverses the NAT.
  ///
  /// Returns a new [NameAddr] with the URI's host/port replaced. The
  /// userinfo, scheme, and URI parameters are preserved verbatim.
  static NameAddr rewriteContactToSource(
    NameAddr contact, {
    required String sourceHost,
    required int sourcePort,
  }) {
    final oldUri = contact.uri;
    if (oldUri.host == sourceHost && oldUri.port == sourcePort) {
      return contact;
    }
    final newUri = SipUri(
      scheme: oldUri.scheme,
      user: oldUri.user,
      password: oldUri.password,
      host: sourceHost,
      port: sourcePort,
      params: oldUri.params,
      headers: oldUri.headers,
    );
    return NameAddr(
      displayName: contact.displayName,
      uri: newUri,
      hasAngleBrackets: contact.hasAngleBrackets,
      params: contact.params,
    );
  }

  /// Combined "the request just arrived from this peer" verdict.
  /// Returns the NAT-state inferred from the top Via + the observed
  /// packet source; callers act on this to decide whether to set the
  /// dialog's "force-rport" flag on subsequent in-dialog requests.
  static NatVerdict classify(
    ViaHeader topVia, {
    required String sourceHost,
    required int sourcePort,
  }) {
    final hostMismatch = _shouldStampReceived(topVia, sourceHost);
    final portMismatch = topVia.port != null && topVia.port != sourcePort;
    final asksForRport = topVia.rportRequested;
    if (!hostMismatch && !portMismatch && !asksForRport) {
      return NatVerdict.unNatted;
    }
    if (asksForRport) {
      return NatVerdict.symmetricRequested;
    }
    return NatVerdict.detectedAsymmetric;
  }

  static String _stripBrackets(String h) =>
      h.startsWith('[') && h.endsWith(']') ? h.substring(1, h.length - 1) : h;
}

/// What [NatRewriter.classify] determined about a peer.
enum NatVerdict {
  /// Source host:port matches the top Via verbatim, and the peer
  /// didn't ask for symmetric responses. No NAT in the path (or it
  /// has full-cone behaviour the registrar/proxy can ignore).
  unNatted,

  /// Peer included `;rport` (valueless) — RFC 3581 — and is
  /// explicitly asking us to use the source address for the
  /// response. Always cooperative; just stamp received/rport.
  symmetricRequested,

  /// Source disagrees with the advertised Via but the peer didn't
  /// ask for symmetric responses. This is the "broken UAC behind
  /// NAT" case: stamp received/rport AND set a dialog-scoped force-
  /// rport bit so future in-dialog requests can target the observed
  /// AOR rather than the bogus advertised one.
  detectedAsymmetric,
}
