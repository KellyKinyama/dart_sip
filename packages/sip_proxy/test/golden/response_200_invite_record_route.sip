SIP/2.0 200 OK
Via: SIP/2.0/UDP bigbox3.site3.atlanta.example.com:5060;branch=z9hG4bKproxy3
Via: SIP/2.0/UDP bigbox2.site2.atlanta.example.com:5060;branch=z9hG4bKproxy2
Via: SIP/2.0/UDP pc33.atlanta.example.com:5060;branch=z9hG4bKproxy1
Record-Route: <sip:bigbox3.site3.atlanta.example.com;lr>
Record-Route: <sip:bigbox2.site2.atlanta.example.com;lr>
To: Bob <sip:bob@biloxi.example.com>;tag=rr-tag
From: Alice <sip:alice@atlanta.example.com>;tag=88a1b2c3
Call-ID: chain-call-01@pc33.atlanta.example.com
CSeq: 1 INVITE
Contact: <sip:bob@192.0.2.4>
Content-Type: application/sdp
Content-Length: 142

v=0
o=bob 2890844528 2890844528 IN IP4 biloxi.example.com
s=-
c=IN IP4 biloxi.example.com
t=0 0
m=audio 51372 RTP/AVP 0
a=rtpmap:0 PCMU/8000
