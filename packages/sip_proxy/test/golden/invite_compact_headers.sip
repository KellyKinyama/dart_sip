INVITE sip:bob@biloxi.example.com SIP/2.0
v: SIP/2.0/UDP pc33.atlanta.example.com:5060;branch=z9hG4bKcomp01
Max-Forwards: 70
t: Bob <sip:bob@biloxi.example.com>
f: Alice <sip:alice@atlanta.example.com>;tag=1928301777
i: compact-call-01@pc33.atlanta.example.com
CSeq: 1 INVITE
m: <sip:alice@pc33.atlanta.example.com>
c: application/sdp
l: 142

v=0
o=alice 53655765 2353687637 IN IP4 pc33.atlanta.example.com
s=-
c=IN IP4 pc33.atlanta.example.com
t=0 0
m=audio 49170 RTP/AVP 0
a=rtpmap:0 PCMU/8000