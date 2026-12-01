import 'dart:convert';

import 'package:drive_sync/config.dart';

/// A file or folder in the locally selected SAF tree.
class LocalEntry {
  final String path;
  final String name;
  final bool isDirectory;
  final int size;
  final int modifiedMs;

  const LocalEntry({
    required this.path,
    required this.name,
    required this.isDirectory,
    required this.size,
    required this.modifiedMs,
  });

  bool get isFile => !isDirectory;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'path': path,
    'name': name,
    'isDirectory': isDirectory,
    'size': size,
    'modifiedMs': modifiedMs,
  };

  factory LocalEntry.fromJson(Map<String, dynamic> json) => LocalEntry(
    path: json['path'] as String,
    name: json['name'] as String,
    isDirectory: json['isDirectory'] as bool,
    size: (json['size'] as num?)?.toInt() ?? 0,
    modifiedMs: (json['modifiedMs'] as num?)?.toInt() ?? 0,
  );
}

/// A file or folder inside the dedicated Google Drive folder.
class RemoteEntry {
  final String id;
  final String path;
  final String name;
  final bool isDirectory;
  final int size;
  final DateTime modified;
  final String? md5;

  const RemoteEntry({
    required this.id,
    required this.path,
    required this.name,
    required this.isDirectory,
    required this.size,
    required this.modified,
    required this.md5,
  });

  bool get isFile => !isDirectory;

  int get modifiedMs => modified.millisecondsSinceEpoch;
}

/// State of a path at the end of the last successful sync.
///
/// It is used to tell "the file disappeared on one side" (a deletion that
/// should be propagated) from "a new file appeared on the other side".
class BaselineEntry {
  final String remoteId;
  final int remoteModifiedMs;
  final int localModifiedMs;
  final String? md5;

  const BaselineEntry({
    required this.remoteId,
    required this.remoteModifiedMs,
    required this.localModifiedMs,
    required this.md5,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
    'rId': remoteId,
    'rMod': remoteModifiedMs,
    'lMod': localModifiedMs,
    'md5': md5,
  };

  factory BaselineEntry.fromJson(Map<String, dynamic> json) => BaselineEntry(
    remoteId: json['rId'] as String,
    remoteModifiedMs: (json['rMod'] as num?)?.toInt() ?? 0,
    localModifiedMs: (json['lMod'] as num?)?.toInt() ?? 0,
    md5: json['md5'] as String?,
  );
}

enum ConflictPolicy { newerWins, keepBoth }

extension ConflictPolicyX on ConflictPolicy {
  String get storageValue => switch (this) {
    ConflictPolicy.newerWins => 'newerWins',
    ConflictPolicy.keepBoth => 'keepBoth',
  };

  static ConflictPolicy fromStorage(String? value) => switch (value) {
    'keepBoth' => ConflictPolicy.keepBoth,
    _ => ConflictPolicy.newerWins,
  };
}

/// One completed operation, shown in the activity log.
class SyncLogEntry {
  final DateTime time;
  final String message;
  final bool isError;

  const SyncLogEntry({
    required this.time,
    required this.message,
    required this.isError,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
    'time': time.toIso8601String(),
    'message': message,
    'isError': isError,
  };

  factory SyncLogEntry.fromJson(Map<String, dynamic> json) => SyncLogEntry(
    time: DateTime.tryParse(json['time'] as String? ?? '') ?? DateTime.now(),
    message: json['message'] as String? ?? '',
    isError: json['isError'] as bool? ?? false,
  );

  String get formattedTime {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
  }
}

/// Summary returned by [SyncEngine.sync].
class SyncResult {
  final DateTime finishedAt;
  final int uploaded;
  final int downloaded;
  final int deletedLocally;
  final int deletedRemotely;
  final int foldersCreated;
  final int conflicts;
  final int checked;
  final List<String> warnings;

  const SyncResult({
    required this.finishedAt,
    required this.uploaded,
    required this.downloaded,
    required this.deletedLocally,
    required this.deletedRemotely,
    required this.foldersCreated,
    required this.conflicts,
    required this.checked,
    required this.warnings,
  });

  int get changes =>
      uploaded +
      downloaded +
      deletedLocally +
      deletedRemotely +
      foldersCreated +
      conflicts;

  String get summary =>
      '$changes change${changes == 1 ? '' : 's'} '
      '($uploaded up, $downloaded down, $deletedLocally local deletes, '
      '$deletedRemotely remote deletes, $foldersCreated folders, '
      '$conflicts conflicts); $checked paths checked.';
}

/// Progress event emitted while a sync is running.
class SyncProgress {
  final String stage;
  final int done;
  final int total;

  const SyncProgress(this.stage, this.done, this.total);
}

/// Serialises/deserialises the baseline snapshot.
abstract final class BaselineCodec {
  static String encode(Map<String, BaselineEntry> baseline) => jsonEncode(
    baseline.map(
      (String key, BaselineEntry value) =>
          MapEntry<String, dynamic>(key, value.toJson()),
    ),
  );

  static Map<String, BaselineEntry> decode(String? raw) {
    if (raw == null || raw.isEmpty) return <String, BaselineEntry>{};
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return <String, BaselineEntry>{};
      return decoded.map(
        (String key, dynamic value) => MapEntry<String, BaselineEntry>(
          key,
          BaselineEntry.fromJson(value as Map<String, dynamic>),
        ),
      );
    } catch (_) {
      return <String, BaselineEntry>{};
    }
  }

  static String keyFor(String accountEmail, String treeUri) =>
      '${AppConfig.prefBaselinePrefix}${Uri.encodeComponent(accountEmail.toLowerCase())}'
      '_${Uri.encodeComponent(treeUri)}';
}
