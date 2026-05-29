REGISTER sip:registrar.biloxi.example.com SIP/2.0
Via: SIP/2.0/UDP edgeproxy.biloxi.example.com:5060;branch=z9hG4bKpath01
Max-Forwards: 70
To: Bob <sip:bob@biloxi.example.com>
From: Bob <sip:bob@biloxi.example.com>;tag=path-tag
Call-ID: 843817637684231@bobspc.biloxi.example.com
CSeq: 1827 REGISTER
Contact: <sip:bob@192.0.2.4>
Path: <sip:edgeproxy.biloxi.example.com;lr>
Supported: path
Expires: 7200
Content-Length: 0

