import 'package:meta/meta.dart';

import 'dispatcher.dart';
import 'message_context.dart';
import 'pseudo_var.dart';
import 'template.dart';

/// What a rule wants done when it matches. Specs can contain
/// [Template] fields that reference pseudo-variables; the engine
/// resolves them into a [RouteAction] (literal-string fields only)
/// when evaluating a request.
sealed class ActionSpec {
  const ActionSpec();

  /// Resolve this spec against [ctx], producing a concrete action.
  RouteAction resolve(
    MessageContext ctx, {
    Map<String, PseudoVarResolver>? extraResolvers,
  });
}

/// Forward the request to a next-hop. [host] is templated; [port]
/// and [transport] are literal (leg 1).
@immutable
final class ForwardSpec extends ActionSpec {
  ForwardSpec({required this.host, this.port, this.transport});

  factory ForwardSpec.literal(String host, {int? port, String? transport}) =>
      ForwardSpec(
        host: Template.literal(host),
        port: port,
        transport: transport,
      );

  final Template host;
  final int? port;
  final String? transport;

  @override
  ForwardAction resolve(
    MessageContext ctx, {
    Map<String, PseudoVarResolver>? extraResolvers,
  }) => ForwardAction(
    host: host.expand(ctx, extraResolvers: extraResolvers),
    port: port,
    transport: transport,
  );
}

/// Send a locally-generated response with [statusCode] and an
/// optional templated [reason].
@immutable
final class ReplySpec extends ActionSpec {
  ReplySpec({required this.statusCode, this.reason});

  factory ReplySpec.literal(int code, [String? reason]) => ReplySpec(
    statusCode: code,
    reason: reason == null ? null : Template.literal(reason),
  );

  final int statusCode;
  final Template? reason;

  @override
  ReplyAction resolve(
    MessageContext ctx, {
    Map<String, PseudoVarResolver>? extraResolvers,
  }) => ReplyAction(
    statusCode: statusCode,
    reason: reason?.expand(ctx, extraResolvers: extraResolvers),
  );
}

/// Drop the request silently (for logging only).
@immutable
final class DropSpec extends ActionSpec {
  DropSpec([this.reason]);

  factory DropSpec.literal([String reason = '']) =>
      DropSpec(reason.isEmpty ? null : Template.literal(reason));

  final Template? reason;

  @override
  DropAction resolve(
    MessageContext ctx, {
    Map<String, PseudoVarResolver>? extraResolvers,
  }) => DropAction(reason?.expand(ctx, extraResolvers: extraResolvers) ?? '');
}

/// Add or replace a header on the forwarded request. The actual
/// rewrite is the caller's job (the engine only emits the intent);
/// see the leg-2 `sip_proxy` adapter.
@immutable
final class SetHeaderSpec extends ActionSpec {
  SetHeaderSpec({required this.name, required this.value});

  factory SetHeaderSpec.literal(String name, String value) =>
      SetHeaderSpec(name: name, value: Template.literal(value));

  final String name;
  final Template value;

  @override
  SetHeaderAction resolve(
    MessageContext ctx, {
    Map<String, PseudoVarResolver>? extraResolvers,
  }) => SetHeaderAction(
    name: name,
    value: value.expand(ctx, extraResolvers: extraResolvers),
  );
}

/// Strip every occurrence of header [name] from the forwarded request.
@immutable
final class RemoveHeaderSpec extends ActionSpec {
  const RemoveHeaderSpec(this.name);
  final String name;

  @override
  RemoveHeaderAction resolve(
    MessageContext ctx, {
    Map<String, PseudoVarResolver>? extraResolvers,
  }) => RemoveHeaderAction(name);
}

// ---------------------------------------------------------------------------
// Resolved (literal-string) action family. Returned by [Engine.evaluate].
// ---------------------------------------------------------------------------

/// A resolved routing action — every field is a concrete value, ready
/// to drive a proxy / UAS runner.
sealed class RouteAction {
  const RouteAction();
}

@immutable
final class ForwardAction extends RouteAction {
  const ForwardAction({required this.host, this.port, this.transport});
  final String host;
  final int? port;
  final String? transport;
  @override
  String toString() {
    final p = port == null ? '' : ':$port';
    final t = transport == null ? '' : '/$transport';
    return 'Forward($host$p$t)';
  }
}

@immutable
final class ReplyAction extends RouteAction {
  const ReplyAction({required this.statusCode, this.reason});
  final int statusCode;
  final String? reason;
  @override
  String toString() => 'Reply($statusCode${reason == null ? '' : ' $reason'})';
}

@immutable
final class DropAction extends RouteAction {
  const DropAction(this.reason);
  final String reason;
  @override
  String toString() => 'Drop($reason)';
}

@immutable
final class SetHeaderAction extends RouteAction {
  const SetHeaderAction({required this.name, required this.value});
  final String name;
  final String value;
  @override
  String toString() => 'SetHeader($name: $value)';
}

@immutable
final class RemoveHeaderAction extends RouteAction {
  const RemoveHeaderAction(this.name);
  final String name;
  @override
  String toString() => 'RemoveHeader($name)';
}

/// Action spec emitted by `dispatch(GROUP_ID)` in the text DSL.
/// Resolves at evaluation time by calling [DispatcherGroup.next] and
/// emitting a [ForwardAction].
@immutable
final class DispatchSpec extends ActionSpec {
  const DispatchSpec(this.group);
  final DispatcherGroup group;

  @override
  ForwardAction resolve(
    MessageContext ctx, {
    Map<String, PseudoVarResolver>? extraResolvers,
  }) {
    final ep = group.next(ctx);
    return ForwardAction(host: ep.host, port: ep.port, transport: ep.transport);
  }
}
