/// Property tests for [TransactionKey] — RFC 3261 §17.2.3 matching.
///
/// Properties:
///   K1. Determinism: parsing the same request bytes twice yields
///       equal keys (and equal hashCodes).
///   K2. Collision freedom: requests that differ in branch, sent-by
///       host, sent-by port, or CSeq method yield pairwise distinct
///       keys across 1000 random draws.
///   K3. ACK collapses to INVITE: an ACK request matches the INVITE
///       server transaction key for the same branch + sent-by
///       (RFC §17.2.3, "the ACK matches the INVITE Server tx").
@Tags(['fsm-property'])
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:test/test.dart';

const _parser = SipParser();
const _cases = 1000;

void main() {
  group('TransactionKey properties', () {
    test('K1. forRequest is deterministic on identical bytes', () {
      for (var i = 0; i < _cases; i++) {
        final r = Random(0x7CD1 ^ i);
        final bytes = _randomRequestBytes(r);
        final a = TransactionKey.forRequest(_parser.parse(bytes) as SipRequest);
        final b = TransactionKey.forRequest(_parser.parse(bytes) as SipRequest);
        expect(a, isNotNull, reason: 'case#$i: key was null');
        expect(b, a, reason: 'case#$i: forRequest not deterministic');
        expect(b.hashCode, a.hashCode, reason: 'case#$i: hashCode unstable');
      }
    });

    test('K2. distinct (branch, sent-by, method) tuples → distinct keys', () {
      // Sample 1000 random requests. Build a map keyed by the
      // discriminating tuple → expect 1:1 mapping to TransactionKey.
      final byTuple = <String, TransactionKey>{};
      for (var i = 0; i < _cases; i++) {
        final r = Random(0x7CD2 ^ i);
        final spec = _randomRequestSpec(r);
        final bytes = Uint8List.fromList(utf8.encode(spec.toWire()));
        final key = TransactionKey.forRequest(
          _parser.parse(bytes) as SipRequest,
        );
        expect(key, isNotNull, reason: 'case#$i');
        // Effective method for matching: ACK collapses to INVITE.
        final effMethod = spec.method == 'ACK' ? 'INVITE' : spec.method;
        final tuple =
            '${spec.branch}|${spec.viaHost}|${spec.viaPort}|$effMethod';
        final existing = byTuple[tuple];
        if (existing != null) {
          // Same tuple → same key required.
          expect(
            key,
            existing,
            reason: 'case#$i: same tuple but different key',
          );
        } else {
          byTuple[tuple] = key!;
        }
      }
      // The forward direction: every distinct tuple must map to a
      // distinct key (no two tuples sharing a TransactionKey).
      final keys = byTuple.values.toSet();
      expect(
        keys.length,
        byTuple.length,
        reason: 'two distinct tuples collapsed to the same TransactionKey',
      );
    });

    test(
      'K3. ACK matches the INVITE server-tx key for same branch/sent-by',
      () {
        for (var i = 0; i < _cases; i++) {
          final r = Random(0x7CD3 ^ i);
          final base = _randomRequestSpec(r);
          // Build the INVITE.
          final inviteSpec = base.copyWith(method: 'INVITE');
          final inviteKey = TransactionKey.forRequest(
            _parser.parse(Uint8List.fromList(utf8.encode(inviteSpec.toWire())))
                as SipRequest,
          );
          // Build the matching ACK — same branch, same sent-by, same
          // CSeq number (we don't care about the number for matching).
          final ackSpec = base.copyWith(method: 'ACK');
          final ackKey = TransactionKey.forRequest(
            _parser.parse(Uint8List.fromList(utf8.encode(ackSpec.toWire())))
                as SipRequest,
          );
          expect(
            ackKey,
            inviteKey,
            reason: 'case#$i: ACK did not match INVITE',
          );
        }
      },
    );
  });
}

// ---------------------------------------------------------------- helpers

const _methodsForKeying = <String>[
  'INVITE',
  'BYE',
  'CANCEL',
  'OPTIONS',
  'REGISTER',
  'MESSAGE',
  'NOTIFY',
  'SUBSCRIBE',
  'INFO',
  'UPDATE',
  'REFER',
  // ACK is special — keep it in to exercise the collapse rule in K2.
  'ACK',
];

class _RequestSpec {
  _RequestSpec({
    required this.method,
    required this.branch,
    required this.viaHost,
    required this.viaPort,
    required this.cseqNumber,
    required this.callId,
    required this.fromTag,
  });

  final String method;
  final String branch;
  final String viaHost;
  final int viaPort;
  final int cseqNumber;
  final String callId;
  final String fromTag;

  _RequestSpec copyWith({String? method}) => _RequestSpec(
    method: method ?? this.method,
    branch: branch,
    viaHost: viaHost,
    viaPort: viaPort,
    cseqNumber: cseqNumber,
    callId: callId,
    fromTag: fromTag,
  );

  String toWire() =>
      '$method sip:bob@example.com SIP/2.0\r\n'
      'Via: SIP/2.0/UDP $viaHost:$viaPort;branch=$branch\r\n'
      'Max-Forwards: 70\r\n'
      'To: <sip:bob@example.com>\r\n'
      'From: <sip:alice@example.com>;tag=$fromTag\r\n'
      'Call-ID: $callId\r\n'
      'CSeq: $cseqNumber ${method == 'ACK' ? 'INVITE' : method}\r\n'
      'Content-Length: 0\r\n'
      '\r\n';
}

_RequestSpec _randomRequestSpec(Random r) => _RequestSpec(
  method: _methodsForKeying[r.nextInt(_methodsForKeying.length)],
  branch: _randomBranch(r),
  viaHost: _randomHost(r),
  viaPort: 1024 + r.nextInt(60000),
  cseqNumber: 1 + r.nextInt(1 << 20),
  callId: '${_randomLabel(r, 8)}@${_randomLabel(r, 6)}.test',
  fromTag: _randomLabel(r, 6),
);

Uint8List _randomRequestBytes(Random r) =>
    Uint8List.fromList(utf8.encode(_randomRequestSpec(r).toWire()));

String _randomBranch(Random r) {
  const alphabet =
      'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
  final sb = StringBuffer('z9hG4bK');
  for (var i = 0; i < 24; i++) {
    sb.write(alphabet[r.nextInt(alphabet.length)]);
  }
  sb.write(r.nextInt(0x7FFFFFFF).toRadixString(16));
  return sb.toString();
}

String _randomHost(Random r) {
  if (r.nextBool()) {
    return '${r.nextInt(254) + 1}.${r.nextInt(255)}.${r.nextInt(255)}.${r.nextInt(254) + 1}';
  }
  return '${_randomLabel(r, 4 + r.nextInt(6))}.${_randomLabel(r, 2 + r.nextInt(4))}';
}

String _randomLabel(Random r, int len) {
  const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
  final sb = StringBuffer();
  for (var i = 0; i < len; i++) {
    sb.write(alphabet[r.nextInt(alphabet.length)]);
  }
  return sb.toString();
}
