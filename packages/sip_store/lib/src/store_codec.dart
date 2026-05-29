import 'dart:convert';

/// Bidirectional conversion between an in-memory value [V] and the
/// string form persisted by file / network backends.
///
/// Implementations must be deterministic and round-trip exact:
/// `decode(encode(v)) == v` for every supported `v`.
abstract interface class StoreCodec<V> {
  String encode(V value);
  V decode(String text);
}

/// Identity codec for `String` values.
final class StringStoreCodec implements StoreCodec<String> {
  const StringStoreCodec();
  @override
  String encode(String value) => value;
  @override
  String decode(String text) => text;
}

/// Decimal integer codec.
final class IntStoreCodec implements StoreCodec<int> {
  const IntStoreCodec();
  @override
  String encode(int value) => value.toString();
  @override
  int decode(String text) => int.parse(text);
}

/// JSON codec — accepts any value `jsonEncode` accepts (Map, List,
/// num, String, bool, null, or types whose `toJson` returns one).
final class JsonStoreCodec<V extends Object> implements StoreCodec<V> {
  const JsonStoreCodec();
  @override
  String encode(V value) => jsonEncode(value);
  @override
  V decode(String text) => jsonDecode(text) as V;
}
