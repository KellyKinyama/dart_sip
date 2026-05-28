import 'dialog.dart';
import 'dialog_state.dart';

/// Storage for [Dialog] instances, keyed by [DialogId].
///
/// Implementations are expected to be safe for use from a single
/// Isolate; cross-Isolate / cross-node sharing belongs in a higher
/// layer.
abstract interface class DialogStore {
  Dialog? get(DialogId id);
  void put(Dialog dialog);
  Dialog? remove(DialogId id);

  /// Snapshot of every stored dialog. Mutation of the returned
  /// collection must not affect the store.
  Iterable<Dialog> get all;
}

/// Simple in-memory [DialogStore] backed by a [Map].
final class InMemoryDialogStore implements DialogStore {
  final Map<DialogId, Dialog> _byId = <DialogId, Dialog>{};

  @override
  Dialog? get(DialogId id) => _byId[id];

  @override
  void put(Dialog dialog) {
    _byId[dialog.id] = dialog;
  }

  @override
  Dialog? remove(DialogId id) => _byId.remove(id);

  @override
  Iterable<Dialog> get all => List<Dialog>.unmodifiable(_byId.values);

  int get length => _byId.length;
}
