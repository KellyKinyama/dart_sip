import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'xml_lite.dart';

/// `Content-Type` of a dialog event package body (RFC 4235).
const dialogInfoContentType = 'application/dialog-info+xml';

/// RFC 4235 §3.7.1 dialog states.
enum DialogInfoState { trying, proceeding, early, confirmed, terminated }

/// Who created the dialog, from the watched entity's point of view.
enum DialogDirection { initiator, recipient }

/// One `<dialog>` of a [DialogInfo] document.
@immutable
final class DialogInfoEntry {
  const DialogInfoEntry({
    required this.id,
    required this.state,
    this.callId,
    this.localTag,
    this.remoteTag,
    this.direction,
    this.remoteIdentity,
    this.remoteDisplay,
  });

  /// Unique within the document (RFC 4235 §4.1.1).
  final String id;
  final DialogInfoState state;
  final String? callId;
  final String? localTag;
  final String? remoteTag;
  final DialogDirection? direction;

  /// The other party's URI (`<remote><identity>`).
  final String? remoteIdentity;
  final String? remoteDisplay;

  @override
  bool operator ==(Object other) =>
      other is DialogInfoEntry &&
      other.id == id &&
      other.state == state &&
      other.callId == callId &&
      other.localTag == localTag &&
      other.remoteTag == remoteTag &&
      other.direction == direction &&
      other.remoteIdentity == remoteIdentity &&
      other.remoteDisplay == remoteDisplay;

  @override
  int get hashCode => Object.hash(
    id,
    state,
    callId,
    localTag,
    remoteTag,
    direction,
    remoteIdentity,
    remoteDisplay,
  );
}

/// An RFC 4235 `dialog-info` document: the dialogs of [entity], e.g. for
/// busy lamp fields. No dialogs means idle.
@immutable
final class DialogInfo {
  const DialogInfo({
    required this.entity,
    required this.version,
    this.full = true,
    this.dialogs = const [],
  });

  /// Parses a `dialog-info` document; tolerant of unknown elements and
  /// namespaces. Throws [FormatException] on anything else.
  factory DialogInfo.parse(String xml) {
    final root = XmlLiteParser(xml).parseDocument();
    if (root.localName != 'dialog-info') {
      throw FormatException('not a dialog-info document: ${root.localName}');
    }
    final entity = root.attrs['entity'];
    final version = int.tryParse(root.attrs['version'] ?? '');
    if (entity == null || version == null) {
      throw const FormatException('dialog-info needs entity and version');
    }
    return DialogInfo(
      entity: entity,
      version: version,
      full: root.attrs['state'] != 'partial',
      dialogs: [
        for (final d in root.elements)
          if (d.localName == 'dialog') _dialog(d),
      ],
    );
  }

  factory DialogInfo.parseBytes(List<int> bytes) =>
      DialogInfo.parse(utf8.decode(bytes));

  final String entity;

  /// Increases with every NOTIFY of a subscription (RFC 4235 §4.1).
  final int version;

  /// `state="full"`; otherwise a partial update.
  final bool full;
  final List<DialogInfoEntry> dialogs;

  /// The busiest state among [dialogs]: confirmed over early/proceeding/
  /// trying; `null` when idle (none, or all terminated).
  DialogInfoState? get summary {
    DialogInfoState? best;
    for (final d in dialogs) {
      if (d.state == DialogInfoState.terminated) continue;
      if (best == null || d.state.index > best.index) best = d.state;
    }
    return best;
  }

  DialogInfo withVersion(int version) => DialogInfo(
    entity: entity,
    version: version,
    full: full,
    dialogs: dialogs,
  );

  String toXml() {
    final sb = StringBuffer()
      ..write('<?xml version="1.0" encoding="UTF-8"?>\n')
      ..write('<dialog-info xmlns="urn:ietf:params:xml:ns:dialog-info" ')
      ..write('version="$version" state="${full ? 'full' : 'partial'}" ')
      ..write('entity="${_attr(entity)}"');
    if (dialogs.isEmpty) {
      sb.write('/>\n');
      return sb.toString();
    }
    sb.write('>\n');
    for (final d in dialogs) {
      sb.write('  <dialog id="${_attr(d.id)}"');
      if (d.callId != null) sb.write(' call-id="${_attr(d.callId!)}"');
      if (d.localTag != null) sb.write(' local-tag="${_attr(d.localTag!)}"');
      if (d.remoteTag != null) {
        sb.write(' remote-tag="${_attr(d.remoteTag!)}"');
      }
      if (d.direction != null) sb.write(' direction="${d.direction!.name}"');
      sb.write('>\n    <state>${d.state.name}</state>\n');
      if (d.remoteIdentity != null) {
        sb.write('    <remote><identity');
        if (d.remoteDisplay != null) {
          sb.write(' display="${_attr(d.remoteDisplay!)}"');
        }
        sb.write('>${_text(d.remoteIdentity!)}</identity></remote>\n');
      }
      sb.write('  </dialog>\n');
    }
    sb.write('</dialog-info>\n');
    return sb.toString();
  }

  Uint8List toBytes() => Uint8List.fromList(utf8.encode(toXml()));

  static DialogInfoEntry _dialog(XmlLiteElement d) {
    final id = d.attrs['id'];
    if (id == null) throw const FormatException('dialog without id');
    DialogInfoState? state;
    String? identity;
    String? display;
    for (final c in d.elements) {
      switch (c.localName) {
        case 'state':
          state = DialogInfoState.values
              .where((s) => s.name == c.text.toLowerCase())
              .firstOrNull;
        case 'remote':
          for (final r in c.elements) {
            if (r.localName == 'identity') {
              identity = r.text;
              display = r.attrs['display'];
            }
          }
      }
    }
    if (state == null) throw FormatException('dialog $id has no known state');
    return DialogInfoEntry(
      id: id,
      state: state,
      callId: d.attrs['call-id'],
      localTag: d.attrs['local-tag'],
      remoteTag: d.attrs['remote-tag'],
      direction: switch (d.attrs['direction']) {
        'initiator' => DialogDirection.initiator,
        'recipient' => DialogDirection.recipient,
        _ => null,
      },
      remoteIdentity: identity,
      remoteDisplay: display,
    );
  }

  static String _attr(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('"', '&quot;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');

  static String _text(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
}
