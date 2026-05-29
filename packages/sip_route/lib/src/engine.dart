import 'package:meta/meta.dart';

import 'action.dart';
import 'message_context.dart';
import 'pseudo_var.dart';
import 'rule.dart';

/// Stateless first-match-wins routing engine.
///
/// Given a [RuleSet], [evaluate] returns the resolved actions of the
/// first rule whose predicate matches the supplied [MessageContext].
/// If no rule matches the result is an empty list (caller decides
/// the default behaviour — typically "drop with log" or "reply 404").
///
/// Custom pseudo-variables can be plumbed through via
/// [extraResolvers]; they are merged on top of [defaultPseudoVars].
@immutable
final class Engine {
  Engine(this.rules, {this.extraResolvers});

  final RuleSet rules;
  final Map<String, PseudoVarResolver>? extraResolvers;

  /// Resolve the first matching rule into a list of [RouteAction]s.
  List<RouteAction> evaluate(MessageContext ctx) {
    for (final rule in rules.rules) {
      if (rule.predicate.evaluate(ctx)) {
        return [
          for (final spec in rule.actions)
            spec.resolve(ctx, extraResolvers: extraResolvers),
        ];
      }
    }
    return const [];
  }

  /// Like [evaluate] but also returns the index of the matched rule
  /// (or `-1` if none matched). Useful for diagnostics.
  ({int ruleIndex, List<RouteAction> actions}) evaluateTraced(
    MessageContext ctx,
  ) {
    for (var i = 0; i < rules.rules.length; i++) {
      final rule = rules.rules[i];
      if (rule.predicate.evaluate(ctx)) {
        return (
          ruleIndex: i,
          actions: [
            for (final spec in rule.actions)
              spec.resolve(ctx, extraResolvers: extraResolvers),
          ],
        );
      }
    }
    return (ruleIndex: -1, actions: const []);
  }
}
