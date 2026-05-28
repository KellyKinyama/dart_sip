/// Fatal transport errors. Non-fatal events use `TransportEvent` instead.
final class TransportError implements Exception {
  TransportError(this.message);

  final String message;

  @override
  String toString() => 'TransportError: $message';
}
