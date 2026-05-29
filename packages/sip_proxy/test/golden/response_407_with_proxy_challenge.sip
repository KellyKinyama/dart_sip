SIP/2.0 407 Proxy Authentication Required
Via: SIP/2.0/UDP pc33.atlanta.example.com:5060;branch=z9hG4bKproxyauth;received=192.0.2.1
To: Bob <sip:bob@biloxi.example.com>;tag=407-tag
From: Alice <sip:alice@atlanta.example.com>;tag=1928301774
Call-ID: proxy-auth-call@pc33.atlanta.example.com
CSeq: 1 INVITE
Proxy-Authenticate: Digest realm="atlanta.example.com", qop="auth", nonce="aabbccddeeff00112233", algorithm=MD5
Content-Length: 0

