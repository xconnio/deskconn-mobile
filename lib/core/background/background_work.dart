import 'dart:async';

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
    this.count = 1,
    this.file = '',
    this.localPort,
    this.remotePort,
    this.done,
    this.total,
    this.notifyWhenDone = false,
    this.savedToDownloads = false,
    this.savedUri,
  });

  final String id;
  final String realm;
  final BackgroundWorkKind kind;

  /// How many: terminal sessions, or ports forwarded.
  final int count;

  /// The file a transfer moves, by name.
  final String file;

  /// The ports of a single forward.
  final int? localPort;
  final int? remotePort;

  /// The bytes a transfer has moved, of [total].
  final int? done;
  final int? total;

  /// The user started it and waits for it, so its end leaves a notice if the app is in the
  /// background: an upload, or a download to the phone, unlike a file fetched to be shown.
  final bool notifyWhenDone;

  /// A download now in the phone's Downloads, which its notice opens.
  final bool savedToDownloads;

  /// The URI its notice opens the saved file with: none before Android 10, where it opens
  /// Downloads only.
  final String? savedUri;

  /// 0 to 1 for a transfer whose size is known.
  double? get progress {
    final done = this.done;
    final total = this.total;
    if (done == null || total == null || total <= 0) return null;
    return (done / total).clamp(0, 1).toDouble();
  }

  BackgroundWorkItem copyWith({int? done, int? total, bool? savedToDownloads, String? savedUri}) => BackgroundWorkItem(
    id: id,
    realm: realm,
    kind: kind,
    count: count,
    file: file,
    localPort: localPort,
    remotePort: remotePort,
    done: done ?? this.done,
    total: total ?? this.total,
    notifyWhenDone: notifyWhenDone,
    savedToDownloads: savedToDownloads ?? this.savedToDownloads,
    savedUri: savedUri ?? this.savedUri,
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

  /// Records how far a transfer has got.
  void update(String id, {required int done, required int total}) {
    final index = items.value.indexWhere((item) => item.id == id);
    if (index == -1) return;
    final next = [...items.value];
    next[index] = next[index].copyWith(done: done, total: total);
    items.value = next;
  }

  /// Records that a download was saved in the phone's Downloads, with the [uri] to open it by.
  void markSavedToDownloads(String id, {String? uri}) {
    final index = items.value.indexWhere((item) => item.id == id);
    if (index == -1) return;
    final next = [...items.value];
    next[index] = next[index].copyWith(savedToDownloads: true, savedUri: uri);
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
    var succeeded = false;
    try {
      final result = await work();
      succeeded = true;
      return result;
    } finally {
      final last = items.value.where((existing) => existing.id == item.id).firstOrNull ?? item;
      remove(item.id);
      _finished.add((item: last, succeeded: succeeded));
    }
  }

  final StreamController<({BackgroundWorkItem item, bool succeeded})> _finished = StreamController.broadcast();

  /// Tracked work as it ends, and whether it succeeded.
  Stream<({BackgroundWorkItem item, bool succeeded})> get finished => _finished.stream;
}
