/// Structured-mutator fuzz smoke test (ROADMAP T4).
///
/// Runs every named structured mutator from
/// `packages/sip_core/tool/structured_mutators.dart` for [_iterations]
/// cases each and asserts the parser-totality contract: every input
/// must either return a [SipMessage] or throw a [SipParseError]. Any
/// other thrown object is a parser bug.
///
/// This is the CI-affordable companion to `tool/fuzz.dart`, which
/// shares the same mutator registry but runs for minutes or hours.
@Tags(['fuzz'])
library;

import 'dart:math';

import 'package:sip_core/sip_core.dart';
import 'package:test/test.dart';

import '../tool/structured_mutators.dart';

const _parser = SipParser();
const _iterations = 200;

void main() {
  group('structured fuzz', () {
    for (final mutator in structuredMutators) {
      test(mutator.name, () {
        for (var i = 0; i < _iterations; i++) {
          final rng = Random(0x5151BABE ^ mutator.name.hashCode ^ i);
          final input = mutator.fn(rng);
          try {
            _parser.parse(input);
          } on SipParseError {
            // accepted contract
          } catch (e, st) {
            fail(
              'mutator ${mutator.name} iter $i: parser threw '
              '${e.runtimeType}: $e\n$st',
            );
          }
        }
      });
    }
  });
}
