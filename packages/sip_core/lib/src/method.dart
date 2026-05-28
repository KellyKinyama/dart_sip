/// Well-known SIP methods (RFC 3261 + common extensions).
///
/// We do not enum-restrict the method on the wire — unknown method tokens
/// are still accepted by the parser and surfaced as a raw string. These
/// constants exist for ergonomic comparison in routing code.
abstract final class SipMethod {
  static const String invite = 'INVITE';
  static const String ack = 'ACK';
  static const String bye = 'BYE';
  static const String cancel = 'CANCEL';
  static const String register = 'REGISTER';
  static const String options = 'OPTIONS';
  static const String info = 'INFO';
  static const String prack = 'PRACK';
  static const String update = 'UPDATE';
  static const String subscribe = 'SUBSCRIBE';
  static const String notify = 'NOTIFY';
  static const String publish = 'PUBLISH';
  static const String message = 'MESSAGE';
  static const String refer = 'REFER';
}
