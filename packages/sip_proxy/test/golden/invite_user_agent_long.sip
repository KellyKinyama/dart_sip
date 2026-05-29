INVITE sip:bob@biloxi.example.com SIP/2.0
Via: SIP/2.0/UDP pc33.atlanta.example.com:5060;rport;branch=z9hG4bKua01
Max-Forwards: 70
To: Bob <sip:bob@biloxi.example.com>
From: Alice <sip:alice@atlanta.example.com>;tag=ua-tag
Call-ID: ua-call-01@pc33.atlanta.example.com
CSeq: 1 INVITE
Contact: <sip:alice@pc33.atlanta.example.com>;+sip.instance="<urn:uuid:00000000-0000-1000-8000-AABBCCDDEEFF>"
User-Agent: dart_sip-test/0.1.0 (corpus golden; harness build)
Allow: INVITE, ACK, CANCEL, OPTIONS, BYE, REFER, NOTIFY, MESSAGE, SUBSCRIBE, INFO, UPDATE, PRACK
Supported: replaces, 100rel, timer, path, outbound, gruu
Content-Length: 0

