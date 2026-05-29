SIP/2.0 183 Session Progress
Via: SIP/2.0/UDP pc33.atlanta.example.com:5060;branch=z9hG4bKsessprog;received=192.0.2.1
To: Bob <sip:bob@biloxi.example.com>;tag=sessprog
From: Alice <sip:alice@atlanta.example.com>;tag=1928301774
Call-ID: a84b4c76e66710
CSeq: 314159 INVITE
Contact: <sip:bob@biloxi.example.com>
Require: 100rel
RSeq: 100
Content-Type: application/sdp
Content-Length: 142

v=0
o=bob 2890844527 2890844527 IN IP4 biloxi.example.com
s=-
c=IN IP4 biloxi.example.com
t=0 0
m=audio 51372 RTP/AVP 0
a=rtpmap:0 PCMU/8000
