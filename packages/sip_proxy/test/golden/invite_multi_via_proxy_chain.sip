INVITE sip:bob@biloxi.example.com SIP/2.0
Via: SIP/2.0/UDP bigbox3.site3.atlanta.example.com:5060;branch=z9hG4bKproxy3
Via: SIP/2.0/UDP bigbox2.site2.atlanta.example.com:5060;branch=z9hG4bKproxy2
Via: SIP/2.0/UDP pc33.atlanta.example.com:5060;branch=z9hG4bKproxy1
Max-Forwards: 67
Record-Route: <sip:bigbox3.site3.atlanta.example.com;lr>
Record-Route: <sip:bigbox2.site2.atlanta.example.com;lr>
To: Bob <sip:bob@biloxi.example.com>
From: Alice <sip:alice@atlanta.example.com>;tag=88a1b2c3
Call-ID: chain-call-01@pc33.atlanta.example.com
CSeq: 1 INVITE
Contact: <sip:alice@pc33.atlanta.example.com>
Content-Type: application/sdp
Content-Length: 142

v=0
o=alice 53655765 2353687637 IN IP4 pc33.atlanta.example.com
s=-
c=IN IP4 pc33.atlanta.example.com
t=0 0
m=audio 49170 RTP/AVP 0
a=rtpmap:0 PCMU/8000