import 'package:meta/meta.dart';

import 'action.dart';
import 'predicate.dart';

/// A single routing rule: a [predicate] guarding an ordered list
/// of [actions].
@immutable
final class Rule {
  Rule({required this.predicate, required List<ActionSpec> actions, this.name})
    : actions = List.unmodifiable(actions);

  /// Optional human-readable label, useful for logs / debugging.
  final String? name;

  final Predicate predicate;
  final List<ActionSpec> actions;
}

/// An ordered collection of rules evaluated as a first-match list.
/// The engine returns the actions of the first rule whose
/// [Rule.predicate] matches. Use a trailing `Pred.always` rule as
/// the default branch.
@immutable
final class RuleSet {
  RuleSet(List<Rule> rules) : rules = List.unmodifiable(rules);
  final List<Rule> rules;

  bool get isEmpty => rules.isEmpty;
  int get length => rules.length;
}
