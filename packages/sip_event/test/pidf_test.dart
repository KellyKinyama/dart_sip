import 'dart:convert';

import 'package:sip_event/sip_event.dart';
import 'package:test/test.dart';

void main() {
  group('PidfDocument', () {
    test('emits canonical XML with a single open tuple', () {
      const doc = PidfDocument(
        entity: 'pres:alice@example.com',
        tuples: [PresenceTuple(id: 't1', status: BasicStatus.open)],
      );
      expect(
        doc.toXmlString(),
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<presence xmlns="urn:ietf:params:xml:ns:pidf" '
        'entity="pres:alice@example.com">\n'
        '  <tuple id="t1">\n'
        '    <status><basic>open</basic></status>\n'
        '  </tuple>\n'
        '</presence>',
      );
    });

    test('emits contact with formatted priority + note + timestamp', () {
      final doc = PidfDocument(
        entity: 'pres:alice@example.com',
        tuples: [
          PresenceTuple(
            id: 't1',
            status: BasicStatus.open,
            contact: 'sip:alice@phone.example',
            contactPriority: 0.8,
            note: 'In a meeting',
            timestamp: DateTime.utc(2026, 6, 1, 12, 34, 56),
          ),
        ],
        note: 'document level',
      );
      final xml = doc.toXmlString();
      expect(
        xml,
        contains('<contact priority="0.8">sip:alice@phone.example</contact>'),
      );
      expect(xml, contains('<note>In a meeting</note>'));
      expect(xml, contains('<timestamp>2026-06-01T12:34:56Z</timestamp>'));
      expect(xml, endsWith('<note>document level</note>\n</presence>'));
    });

    test('priority round-trips 1.0 as "1" and 0.0 as "0"', () {
      const a = PidfDocument(
        entity: 'x',
        tuples: [
          PresenceTuple(
            id: 'a',
            status: BasicStatus.open,
            contact: 'sip:a@x',
            contactPriority: 1,
          ),
        ],
      );
      const b = PidfDocument(
        entity: 'x',
        tuples: [
          PresenceTuple(
            id: 'b',
            status: BasicStatus.closed,
            contact: 'sip:b@x',
            contactPriority: 0,
          ),
        ],
      );
      expect(a.toXmlString(), contains('priority="1"'));
      expect(b.toXmlString(), contains('priority="0"'));
    });

    test('escapes & < > " in attrs and & < > in text', () {
      const doc = PidfDocument(
        entity: 'pres:a&b<c>"d',
        tuples: [
          PresenceTuple(
            id: 't',
            status: BasicStatus.open,
            note: 'Tom & Jerry <fan>',
          ),
        ],
      );
      final xml = doc.toXmlString();
      expect(xml, contains('entity="pres:a&amp;b&lt;c&gt;&quot;d"'));
      expect(xml, contains('<note>Tom &amp; Jerry &lt;fan&gt;</note>'));
    });

    test('rejects out-of-range priority', () {
      const doc = PidfDocument(
        entity: 'x',
        tuples: [
          PresenceTuple(
            id: 'a',
            status: BasicStatus.open,
            contact: 'sip:a@x',
            contactPriority: 1.5,
          ),
        ],
      );
      expect(doc.toXmlString, throwsArgumentError);
    });

    test('toBytes returns UTF-8 encoded XML', () {
      const doc = PidfDocument(
        entity: 'x',
        tuples: [PresenceTuple(id: 't', status: BasicStatus.open)],
      );
      expect(utf8.decode(doc.toBytes()), doc.toXmlString());
    });

    test('media type constant matches RFC 3863', () {
      expect(PidfDocument.mediaType, 'application/pidf+xml');
    });
  });

  group('PidfDocument.parse', () {
    test('round-trips canonical output', () {
      final original = PidfDocument(
        entity: 'pres:alice@example.com',
        tuples: [
          PresenceTuple(
            id: 't1',
            status: BasicStatus.open,
            contact: 'sip:alice@phone.example',
            contactPriority: 0.8,
            note: 'In a meeting',
            timestamp: DateTime.utc(2026, 6, 1, 12, 34, 56),
          ),
          const PresenceTuple(id: 't2', status: BasicStatus.closed),
        ],
        note: 'doc level',
      );
      final reparsed = PidfDocument.parse(original.toXmlString());
      expect(reparsed.toXmlString(), original.toXmlString());
      expect(reparsed.entity, 'pres:alice@example.com');
      expect(reparsed.tuples, hasLength(2));
      expect(reparsed.tuples[0].contactPriority, 0.8);
      expect(
        reparsed.tuples[0].timestamp,
        DateTime.utc(2026, 6, 1, 12, 34, 56),
      );
      expect(reparsed.tuples[1].status, BasicStatus.closed);
      expect(reparsed.note, 'doc level');
    });

    test('parses an RFC 3863-style document', () {
      const xml =
          '<?xml version="1.0" encoding="UTF-8"?>\n'
          '<presence xmlns="urn:ietf:params:xml:ns:pidf"\n'
          '          entity="pres:someone@example.com">\n'
          '  <tuple id="sg89ae">\n'
          '    <status>\n'
          '      <basic>open</basic>\n'
          '    </status>\n'
          '    <contact priority="0.8">tel:+09012345678</contact>\n'
          '  </tuple>\n'
          '</presence>';
      final doc = PidfDocument.parse(xml);
      expect(doc.entity, 'pres:someone@example.com');
      expect(doc.tuples.single.id, 'sg89ae');
      expect(doc.tuples.single.status, BasicStatus.open);
      expect(doc.tuples.single.contact, 'tel:+09012345678');
      expect(doc.tuples.single.contactPriority, 0.8);
    });

    test('ignores foreign-namespace extensions inside <presence>', () {
      const xml =
          '<?xml version="1.0"?>'
          '<presence xmlns="urn:ietf:params:xml:ns:pidf"'
          ' xmlns:dm="urn:ietf:params:xml:ns:pidf:data-model"'
          ' entity="pres:a@b">'
          '<dm:person id="p1"><dm:note>busy</dm:note></dm:person>'
          '<tuple id="t1"><status><basic>open</basic></status></tuple>'
          '</presence>';
      final doc = PidfDocument.parse(xml);
      expect(doc.tuples, hasLength(1));
      expect(doc.tuples.single.id, 't1');
    });

    test('decodes XML entities in attrs and text', () {
      const xml =
          '<?xml version="1.0"?>'
          '<presence xmlns="urn:ietf:params:xml:ns:pidf"'
          ' entity="pres:a&amp;b">'
          '<tuple id="t"><status><basic>open</basic></status>'
          '<note>Tom &amp; Jerry &lt;fan&gt;</note></tuple>'
          '</presence>';
      final doc = PidfDocument.parse(xml);
      expect(doc.entity, 'pres:a&b');
      expect(doc.tuples.single.note, 'Tom & Jerry <fan>');
    });

    test('parses CDATA inside note', () {
      const xml =
          '<?xml version="1.0"?>'
          '<presence xmlns="urn:ietf:params:xml:ns:pidf" entity="x">'
          '<tuple id="t"><status><basic>open</basic></status>'
          '<note><![CDATA[a < b & c > d]]></note></tuple>'
          '</presence>';
      final doc = PidfDocument.parse(xml);
      expect(doc.tuples.single.note, 'a < b & c > d');
    });

    test('parseBytes goes through UTF-8', () {
      const doc = PidfDocument(
        entity: 'x',
        tuples: [PresenceTuple(id: 't', status: BasicStatus.open)],
      );
      final r = PidfDocument.parseBytes(doc.toBytes());
      expect(r.entity, 'x');
      expect(r.tuples.single.status, BasicStatus.open);
    });

    test('rejects non-presence root', () {
      expect(
        () => PidfDocument.parse(
          '<?xml version="1.0"?><other xmlns="urn:ietf:params:xml:ns:pidf"/>',
        ),
        throwsFormatException,
      );
    });

    test('rejects wrong namespace', () {
      expect(
        () => PidfDocument.parse(
          '<?xml version="1.0"?><presence xmlns="urn:other" entity="x"/>',
        ),
        throwsFormatException,
      );
    });

    test('rejects missing entity', () {
      expect(
        () => PidfDocument.parse(
          '<?xml version="1.0"?><presence xmlns="urn:ietf:params:xml:ns:pidf"/>',
        ),
        throwsFormatException,
      );
    });

    test('rejects tuple without <basic>', () {
      const xml =
          '<presence xmlns="urn:ietf:params:xml:ns:pidf" entity="x">'
          '<tuple id="t"/></presence>';
      expect(() => PidfDocument.parse(xml), throwsFormatException);
    });

    test('rejects unknown <basic> value', () {
      const xml =
          '<presence xmlns="urn:ietf:params:xml:ns:pidf" entity="x">'
          '<tuple id="t"><status><basic>unsure</basic></status></tuple>'
          '</presence>';
      expect(() => PidfDocument.parse(xml), throwsFormatException);
    });

    test('rejects priority out of range', () {
      const xml =
          '<presence xmlns="urn:ietf:params:xml:ns:pidf" entity="x">'
          '<tuple id="t"><status><basic>open</basic></status>'
          '<contact priority="1.5">sip:a@b</contact></tuple></presence>';
      expect(() => PidfDocument.parse(xml), throwsFormatException);
    });

    test('rejects mismatched close tag', () {
      const xml =
          '<presence xmlns="urn:ietf:params:xml:ns:pidf" entity="x">'
          '<tuple id="t"></wrong></presence>';
      expect(() => PidfDocument.parse(xml), throwsFormatException);
    });

    test('rejects undeclared prefix', () {
      const xml = '<dm:person xmlns="urn:x"/>';
      expect(() => PidfDocument.parse(xml), throwsFormatException);
    });
  });
}
