OPTIONS sip:ping@example.com SIP/2.0
Via: SIP/2.0/UDP probe.example.com:5060;branch=z9hG4bKping01
Max-Forwards: 0
To: <sip:ping@example.com>
From: <sip:probe@example.com>;tag=keepalive
Call-ID: keepalive-1@probe.example.com
CSeq: 1 OPTIONS
Content-Length: 0

