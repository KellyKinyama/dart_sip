# sip_quic

SIP over QUIC for dart_sip: `QuicSipTransport`, a `SipTransport` like UDP,
TCP, TLS, WS and WSS, on [dart-quiche](../../../dart-quiche) (pure Dart
QUIC and TLS 1.3).

There is no RFC for SIP over QUIC. This is dart_sip's mapping, for our
own clients and servers:

| | |
|---|---|
| Transport | QUIC v1 (RFC 9000, TLS 1.3 per RFC 9001) on UDP, default port 443 |
| ALPN | `sip` |
| Via / URI | `SIP/2.0/QUIC`, `transport=quic` (`TransportProtocol.quic`, secure like TLS) |
| Streams | **one bidirectional stream per transaction**: a request opens a stream from its sender, and its responses come back on it |
| Framing | as SIP over TCP (RFC 3261 §18.3): `Content-Length` |
| Stream ends | a non-INVITE request goes with FIN; an INVITE's sender ends its side after the final response (on a 2xx at once, since the ACK of a 2xx is its own transaction on a new stream; on a non-2xx after sending the ACK on the INVITE's stream); the responder ends its side with the final response; an ACK opens a stream and ends it |
| Keep-alive | the side that opened the connection sends a QUIC PING every 25 s; QUIC idle timeout 5 minutes |
| Migration | packets are matched to connections by connection ID: a client whose address changes keeps its connection (RFC 9000 §9, below) |
| Certificates | a dialled peer's chain is validated against `trustStore`, or the OS roots (`loadSystemTrustStore`), and its name against `serverNameFor` |
| DNS (not registered) | SRV `_sips._quic.<domain>`, NAPTR `SIPS+D2Q` |

Transactions never wait for each other: a lost packet delays only its
own stream, unlike SIP over TCP or TLS.

```dart
final server = QuicSipTransport(
  bindAddress: InternetAddress.anyIPv4,
  port: 443,
  certificate: loadServerCertFromPem(certPem: chain, keyPem: key),
);
final phone = QuicSipTransport(
  bindAddress: InternetAddress.anyIPv4,
  port: 0, // client only: no certificate, takes no connections
  serverNameFor: (_) => 'sbc.example.com',
);
```

## Connection migration

A phone moving from Wi-Fi to mobile data, or behind a NAT that changes
its mapping, keeps its connection, registration and calls:

* **Server side.** When an authenticated 1-RTT packet newer than any
  before arrives from a new address, the connection moves there and
  sends a PATH_CHALLENGE; until it is answered it sends at most three
  times what that address sent (anti-amplification). An address that
  doesn't answer within `pathValidationTimeout` (3 s) is dropped for the
  last validated one. Replayed or delayed packets move nothing, and only
  clients migrate. The SIP layer may keep sending to the peer's old
  address (where it registered from): it still leads to the connection.
  `pathChanges` reports every move.
* **Client side.** `rebind()` moves the transport to a new socket and
  announces it with a PING; it happens by itself when the host's
  addresses change (checked every `networkCheckInterval`, 5 s) or the
  socket fails.
* **Connection IDs.** Both ends keep the other supplied with spare
  connection IDs; each move (a client's rebind, the server following a
  client) switches to one not used before and retires the old, so a path
  observer can't link the addresses (RFC 9000 §9.5). The congestion
  window and RTT estimate restart on a new path (§9.4; not for a
  port-only NAT rebinding).

Not done yet: 0-RTT.
