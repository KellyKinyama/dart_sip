PUBLISH sip:presentity@example.com SIP/2.0
Via: SIP/2.0/UDP pua.example.com:5060;branch=z9hG4bKpub01
Max-Forwards: 70
To: <sip:presentity@example.com>
From: <sip:presentity@example.com>;tag=1234
Call-ID: pub01@pua.example.com
CSeq: 1 PUBLISH
Event: presence
Expires: 3600
Content-Type: application/pidf+xml
Content-Length: 210

<?xml version="1.0" encoding="UTF-8"?>
<presence xmlns="urn:ietf:params:xml:ns:pidf" entity="sip:presentity@example.com">
  <tuple id="t1">
    <status><basic>open</basic></status>
  </tuple>
</presence>
