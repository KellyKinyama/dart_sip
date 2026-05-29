SIP/2.0 401 Unauthorized
Via: SIP/2.0/UDP bobspc.biloxi.example.com:5060;branch=z9hG4bKauth01;received=192.0.2.4
To: Bob <sip:bob@biloxi.example.com>;tag=401-tag
From: Bob <sip:bob@biloxi.example.com>;tag=auth-tag
Call-ID: 843817637684240@bobspc.biloxi.example.com
CSeq: 1829 REGISTER
WWW-Authenticate: Digest realm="biloxi.example.com", qop="auth", nonce="f84f1cec41e6cbe5aea9c8e88d359", opaque="", stale=FALSE, algorithm=MD5
Content-Length: 0

