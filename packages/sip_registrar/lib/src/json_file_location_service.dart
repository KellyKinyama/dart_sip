import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'binding.dart';
import 'location_service.dart';

/// JSON-file-backed [LocationService]. Suitable as a reference
/// persistent backend for single-process registrars whose binding
/// volume is modest (REGISTER traffic is naturally low-rate). Every
/// mutation rewrites the entire file atomically via `<path>.tmp` +
/// rename so a crash mid-write cannot leave the on-disk store half
/// written.
///
/// Load the existing file with [open]:
///
/// ```dart
/// final svc = await JsonFileLocationService.open(File('bindings.json'));
/// ```
///
/// Corrupt or unreadable JSON throws on [open]. A missing file is
/// treated as empty.
final class JsonFileLocationService implements LocationService {
  JsonFileLocationService._(this.file, this._bindings);

  /// On-disk file backing this store. The directory must exist.
  final File file;

  final Map<String, Map<String, Binding>> _bindings;

  /// Serializes mutations so concurrent writes can't interleave on
  /// the same file handle.
  final _writeLock = _AsyncMutex();

  /// Open or create a JSON-backed location service at [file].
  ///
  /// If [file] exists and contains valid JSON in the expected shape,
  /// its bindings are loaded into memory. If it doesn't exist, the
  /// service starts empty. Malformed JSON throws [FormatException].
  static Future<JsonFileLocationService> open(File file) async {
    final loaded = <String, Map<String, Binding>>{};
    if (await file.exists()) {
      final raw = await file.readAsString();
      if (raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is! Map<String, dynamic>) {
          throw FormatException(
            'JsonFileLocationService: expected top-level JSON object, '
            'got ${decoded.runtimeType}',
            raw,
          );
        }
        decoded.forEach((aor, list) {
          if (list is! List) {
            throw FormatException(
              'JsonFileLocationService: expected JSON array for "$aor"',
              raw,
            );
          }
          final inner = <String, Binding>{};
          for (final item in list) {
            if (item is! Map<String, dynamic>) {
              throw FormatException(
                'JsonFileLocationService: binding entry under "$aor" '
                'is not an object',
                raw,
              );
            }
            final b = _bindingFromJson(item);
            inner[b.contactUriKey] = b;
          }
          if (inner.isNotEmpty) loaded[aor] = inner;
        });
      }
    }
    return JsonFileLocationService._(file, loaded);
  }

  @override
  Future<List<Binding>> get(String aor) async {
    final m = _bindings[aor];
    if (m == null || m.isEmpty) return const <Binding>[];
    return m.values.toList(growable: false);
  }

  @override
  Future<void> upsert(Binding binding) async {
    final m = _bindings.putIfAbsent(binding.aor, () => <String, Binding>{});
    m[binding.contactUriKey] = binding;
    await _persist();
  }

  @override
  Future<bool> remove(String aor, String contactUriKey) async {
    final m = _bindings[aor];
    if (m == null) return false;
    final removed = m.remove(contactUriKey);
    if (m.isEmpty) _bindings.remove(aor);
    if (removed != null) await _persist();
    return removed != null;
  }

  @override
  Future<void> removeAll(String aor) async {
    if (_bindings.remove(aor) != null) await _persist();
  }

  @override
  Future<void> sweep(DateTime now) async {
    var dirty = false;
    for (final aor in _bindings.keys.toList(growable: false)) {
      final m = _bindings[aor]!;
      final before = m.length;
      m.removeWhere((_, b) => !b.expiresAt.isAfter(now));
      if (m.length != before) dirty = true;
      if (m.isEmpty) _bindings.remove(aor);
    }
    if (dirty) await _persist();
  }

  /// Total binding count across all AORs (test helper).
  int get totalBindings =>
      _bindings.values.fold(0, (sum, m) => sum + m.length);

  Future<void> _persist() async {
    final snapshot = <String, List<Map<String, dynamic>>>{};
    _bindings.forEach((aor, m) {
      snapshot[aor] = m.values.map(_bindingToJson).toList(growable: false);
    });
    final encoded = jsonEncode(snapshot);
    await _writeLock.run(() async {
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(encoded, flush: true);
      if (await file.exists()) await file.delete();
      await tmp.rename(file.path);
    });
  }

  static Map<String, dynamic> _bindingToJson(Binding b) => <String, dynamic>{
        'aor': b.aor,
        'contactUriKey': b.contactUriKey,
        'contact': b.contact.toString(),
        'callId': b.callId,
        'cseq': b.cseq,
        'expiresAt': b.expiresAt.toUtc().toIso8601String(),
        if (b.q != null) 'q': b.q,
        if (b.source case final s?)
          'source': <String, dynamic>{
            'protocol': s.protocol.name,
            'address': s.address.address,
            'port': s.port,
          },
      };

  static Binding _bindingFromJson(Map<String, dynamic> j) {
    final qRaw = j['q'];
    final src = j['source'] as Map<String, dynamic>?;
    return Binding(
      aor: j['aor']! as String,
      contactUriKey: j['contactUriKey']! as String,
      contact: NameAddr.parse(j['contact']! as String),
      callId: j['callId']! as String,
      cseq: (j['cseq']! as num).toInt(),
      expiresAt: DateTime.parse(j['expiresAt']! as String),
      q: qRaw == null ? null : (qRaw as num).toDouble(),
      source: src == null
          ? null
          : Endpoint(
              address: InternetAddress(src['address']! as String),
              port: (src['port']! as num).toInt(),
              protocol:
                  TransportProtocol.values.byName(src['protocol']! as String),
            ),
    );
  }
}

/// Tiny single-slot async mutex so persist() calls don't interleave.
final class _AsyncMutex {
  Future<void> _last = Future<void>.value();

  Future<T> run<T>(Future<T> Function() body) {
    final completer = Completer<T>();
    final prev = _last;
    _last = completer.future.then((_) {}, onError: (_) {});
    prev.whenComplete(() async {
      try {
        completer.complete(await body());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }
}
