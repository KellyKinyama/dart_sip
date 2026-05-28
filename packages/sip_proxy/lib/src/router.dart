import 'package:sip_transport/sip_transport.dart';

import 'routing_action.dart';

/// Pluggable decision layer. The proxy runner asks the router what to do
/// with every inbound message and then carries out the returned actions
/// against the transport.
abstract interface class Router {
  Future<List<RoutingAction>> route(InboundSipMessage message);
}
