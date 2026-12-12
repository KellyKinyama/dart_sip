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
| Keep-alive | the side that opened the connection sends a CRLF-only stream every 25 s; QUIC idle timeout 5 minutes |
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

Not done yet: connection migration (the client must rebind its socket
when the network changes), full chain validation without a supplied
`TrustStore`, 0-RTT.
