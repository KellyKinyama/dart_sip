import 'package:meta/meta.dart';

/// Role this end of a [Dialog] plays — the User Agent that
/// constructed the dialog from a received INVITE is the UAS half;
/// the User Agent that constructed it from the response to an INVITE
/// it itself sent is the UAC half. The distinction governs which side
/// of From/To carries the local tag (RFC 3261 §12.1).
enum DialogRole { uas, uac }

/// Dialog lifecycle states (RFC 3261 §12).
///
/// * [early] — created by a provisional response (101–199) that
///   carries a To-tag.
/// * [confirmed] — promoted by the first 2xx final response.
/// * [terminated] — torn down by BYE, a fatal failure response, or
///   timeout (RFC 3261 §12.3 / §15).
enum DialogState { early, confirmed, terminated }

/// Identifier triple for a SIP dialog (RFC 3261 §12.1.1): the
/// Call-ID plus the local and remote tags, where "local" / "remote"
/// are relative to the entity holding this identifier.
///
/// Two endpoints participating in the same dialog will each see the
/// same Call-ID but their `local` / `remote` tag labels will be the
/// mirror of each other's.
@immutable
final class DialogId {
  const DialogId({
    required this.callId,
    required this.localTag,
    required this.remoteTag,
  });

  final String callId;
  final String localTag;
  final String remoteTag;

  @override
  bool operator ==(Object other) =>
      other is DialogId &&
      other.callId == callId &&
      other.localTag == localTag &&
      other.remoteTag == remoteTag;

  @override
  int get hashCode => Object.hash(callId, localTag, remoteTag);

  @override
  String toString() => '$callId/$localTag/$remoteTag';
}
