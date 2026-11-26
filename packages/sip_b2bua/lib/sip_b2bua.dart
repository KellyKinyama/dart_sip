/// Minimal back-to-back user agent (B2BUA).
///
/// Composes [TransactionalUasRunner] (A-leg ingress) and
/// [TransactionalUacRunner] (B-leg egress) and bridges an inbound
/// INVITE into a fresh outbound INVITE. Response codes / bodies /
/// content types are mirrored end-to-end.
library;

export 'src/b2bua.dart';
export 'src/sdp_answer.dart';
