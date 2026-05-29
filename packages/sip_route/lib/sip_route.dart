/// Declarative routing layer for dart_sip (ROADMAP P22, leg 1).
///
/// Build an [Engine] from an ordered list of [Rule]s. Each rule has a
/// [Predicate] and a list of [ActionSpec]s. On evaluation the first
/// matching rule's specs are resolved against a [MessageContext] —
/// pseudo-variables (`$rm`, `$ru`, `$hdr(Foo)`, ...) are expanded via
/// [Template] — and the engine returns a `List<RouteAction>`.
///
/// This is the *data model + evaluator* layer. A text-DSL parser, hot
/// reload, and a `sip_proxy.Router` adapter ship in later legs.
library;

export 'src/action.dart';
export 'src/cidr.dart';
export 'src/config_bag.dart';
export 'src/dispatcher.dart';
export 'src/engine.dart';
export 'src/engine_holder.dart';
export 'src/message_context.dart';
export 'src/predicate.dart';
export 'src/pseudo_var.dart';
export 'src/rule.dart';
export 'src/script.dart';
export 'src/script_hot_loader.dart';
export 'src/template.dart';
