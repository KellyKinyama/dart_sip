import 'package:sip_event/sip_event.dart';
import 'package:test/test.dart';

void main() {
  test('round-trips dialogs, and summarises the busiest state', () {
    const info = DialogInfo(
      entity: 'sip:101@pbx.test',
      version: 3,
      dialogs: [
        DialogInfoEntry(
          id: 'd1',
          state: DialogInfoState.early,
          callId: 'abc@host',
          direction: DialogDirection.recipient,
          remoteIdentity: 'sip:100@pbx.test',
          remoteDisplay: 'Alice & "Co"',
        ),
        DialogInfoEntry(id: 'd2', state: DialogInfoState.confirmed),
      ],
    );

    final back = DialogInfo.parse(info.toXml());
    expect(back.entity, 'sip:101@pbx.test');
    expect(back.version, 3);
    expect(back.full, isTrue);
    expect(back.dialogs, info.dialogs);
    expect(back.summary, DialogInfoState.confirmed);
  });

  test('an idle entity has no dialogs and no summary', () {
    const idle = DialogInfo(entity: 'sip:101@pbx.test', version: 0);
    expect(idle.toXml(), contains('state="full" entity="sip:101@pbx.test"/>'));
    expect(DialogInfo.parse(idle.toXml()).summary, isNull);
  });

  test('reads a typical phone document with prefixes and extras', () {
    final info = DialogInfo.parse('''
<?xml version="1.0"?>
<d:dialog-info xmlns:d="urn:ietf:params:xml:ns:dialog-info" version="7"
    state="partial" entity="sip:bob@example.com">
  <d:dialog id="x" direction="initiator">
    <d:state event="replaced">terminated</d:state>
    <d:duration>12</d:duration>
  </d:dialog>
</d:dialog-info>''');
    expect(info.full, isFalse);
    expect(info.dialogs.single.direction, DialogDirection.initiator);
    expect(info.summary, isNull, reason: 'terminated is idle');
  });

  test('rejects documents that are not dialog-info', () {
    expect(
      () => DialogInfo.parse('<presence entity="x"/>'),
      throwsFormatException,
    );
    expect(
      () => DialogInfo.parse('<dialog-info entity="x"/>'),
      throwsFormatException,
      reason: 'no version',
    );
  });
}
