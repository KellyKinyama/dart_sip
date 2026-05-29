NOTIFY sip:watcher@watcherhost.example.com SIP/2.0
Via: SIP/2.0/UDP pres.example.com:5060;branch=z9hG4bKnot01
Max-Forwards: 70
To: <sip:watcher@example.com>;tag=xfg9
From: <sip:presentity@example.com>;tag=ffd2
Call-ID: 2010@watcherhost.example.com
CSeq: 8775 NOTIFY
Contact: <sip:presentity@pres.example.com>
Event: presence
Subscription-State: active;expires=599
Content-Type: application/pidf+xml
Content-Length: 212

<?xml version="1.0" encoding="UTF-8"?>
<presence xmlns="urn:ietf:params:xml:ns:pidf" entity="sip:presentity@example.com">
  <tuple id="tup1">
    <status><basic>open</basic></status>
  </tuple>
</presence>
