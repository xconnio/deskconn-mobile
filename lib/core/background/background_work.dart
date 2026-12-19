import 'package:flutter/foundation.dart';

/// What a piece of [BackgroundWork] is.
enum BackgroundWorkKind { terminal, portForward, upload, download }

/// Ongoing work the user started that needs a live connection to its desktop even while the app
/// is in the background, such as a port forward or a file transfer. The app keeps its connection
/// and the background service only for these.
@immutable
class BackgroundWorkItem {
  const BackgroundWorkItem({
    required this.id,
    required this.realm,
    required this.kind,
    required this.label,
    this.progress,
  });

  final String id;
  final String realm;
  final BackgroundWorkKind kind;

  /// What the notification says, e.g. "Uploading notes.txt".
  final String label;

  /// 0 to 1 for a transfer whose size is known.
  final double? progress;

  BackgroundWorkItem copyWith({String? label, double? progress}) => BackgroundWorkItem(
    id: id,
    realm: realm,
    kind: kind,
    label: label ?? this.label,
    progress: progress ?? this.progress,
  );
}

/// The [BackgroundWorkItem]s in progress, most recent last.
class BackgroundWork {
  BackgroundWork._();
  static final instance = BackgroundWork._();

  final ValueNotifier<List<BackgroundWorkItem>> items = ValueNotifier(const []);

  /// Whether some work needs [realm]'s connection.
  bool keeps(String realm) => items.value.any((item) => item.realm == realm);

  void add(BackgroundWorkItem item) {
    items.value = [
      for (final existing in items.value)
        if (existing.id != item.id) existing,
      item,
    ];
  }

  void update(String id, {String? label, double? progress}) {
    final index = items.value.indexWhere((item) => item.id == id);
    if (index == -1) return;
    final next = [...items.value];
    next[index] = next[index].copyWith(label: label, progress: progress);
    items.value = next;
  }

  void remove(String id) {
    if (!items.value.any((item) => item.id == id)) return;
    items.value = [
      for (final item in items.value)
        if (item.id != id) item,
    ];
  }

  /// Runs [work] as a [BackgroundWorkItem], removed once it ends either way.
  Future<T> track<T>(BackgroundWorkItem item, Future<T> Function() work) async {
    add(item);
    try {
      return await work();
    } finally {
      remove(item.id);
    }
  }
}
