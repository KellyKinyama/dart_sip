/// RFC 3261 §10.3 SIP Registrar.
///
/// In-memory [LocationService] for AOR → contact bindings plus a
/// [Registrar] that processes REGISTER requests (Min-Expires 423,
/// `*` wildcard de-registration, Call-ID/CSeq ordering, query mode)
/// and optionally challenges with Digest auth through `sip_auth`.
library;

export 'src/binding.dart';
export 'src/json_file_location_service.dart';
export 'src/location_service.dart';
export 'src/registrar.dart';
export 'src/registrar_runner.dart';
