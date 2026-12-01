import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:_discoveryapis_commons/_discoveryapis_commons.dart' as commons;
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'config.dart';
import 'google_drive.dart';
import 'models.dart';
import 'saf_local.dart';

/// Two-way synchroniser between a picked Android folder and a dedicated
/// Google Drive folder.
class SyncEngine {
  SyncEngine({
    required this.saf,
    required this.prefs,
    this.onProgress,
    this.onLog,
  });

  final SafLocalFiles saf;
  final SharedPreferences prefs;
  final void Function(SyncProgress progress)? onProgress;
  final void Function(String message, {bool isError})? onLog;

  static const String _folderMime = 'application/vnd.google-apps.folder';
  static const String _googleWorkspacePrefix = 'application/vnd.google-apps.';
  static const String _fields =
      'nextPageToken,files(id,name,mimeType,modifiedTime,size,md5Checksum,parents)';
  static const String _createdFields =
      'id,name,mimeType,modifiedTime,size,md5Checksum';
  static const int _maxDepth = 40;
  static const int _maxEntries = 50000;

  /// Resumable uploads retry each chunk and can recover from brief network
  /// drops, which multipart uploads cannot.
  static final commons.ResumableUploadOptions _uploadOptions =
      commons.ResumableUploadOptions(
        numberOfAttempts: 5,
        chunkSize: 4 * 1024 * 1024,
      );

  int _uploaded = 0;
  int _downloaded = 0;
  int _deletedLocally = 0;
  int _deletedRemotely = 0;
  int _foldersCreated = 0;
  int _conflicts = 0;
  final List<String> _warnings = <String>[];

  final Map<String, String> _remoteDirIds = <String, String>{};
  final Set<String> _localDirs = <String>{};
  final Set<String> _remoteDirs = <String>{};
  final Map<String, LocalEntry> _localFiles = <String, LocalEntry>{};
  final Map<String, RemoteEntry> _remoteFiles = <String, RemoteEntry>{};
  Map<String, BaselineEntry> _baseline = <String, BaselineEntry>{};

  late String _treeUri;
  late drive.DriveApi _api;
  late String _accountEmail;
  late ConflictPolicy _conflictPolicy;

  Future<SyncResult> sync({
    required String treeUri,
    required DriveSession session,
  }) async {
    try {
      return await _syncInner(treeUri: treeUri, session: session);
    } catch (error) {
      final String message = 'Sync failed: ${_describe(error)}';
      await prefs.setString(AppConfig.prefLastStatus, message);
      _warn(message);
      rethrow;
    }
  }

  Future<SyncResult> _syncInner({
    required String treeUri,
    required DriveSession session,
  }) async {
    _resetCounters();
    _treeUri = treeUri;
    _api = session.api;
    _accountEmail = session.email;
    _conflictPolicy = ConflictPolicyX.fromStorage(
      prefs.getString(AppConfig.prefConflictPolicy),
    );

    _emit('Starting sync…');
    _progress('Connecting', 0, 1);
    final String rootId = await _ensureDriveRoot();

    _progress('Reading local files', 0, 0);
    await _indexLocal('', 0);

    _progress('Reading Google Drive', 0, 0);
    _remoteDirIds[''] = rootId;
    await _indexRemote(rootId, '', 0);

    _baseline = BaselineCodec.decode(
      prefs.getString(BaselineCodec.keyFor(_accountEmail, _treeUri)),
    );

    final List<_Action> actions = _planActions();
    final int total = actions.length;
    _progress('Syncing', 0, total);

    for (int i = 0; i < actions.length; i++) {
      await _apply(actions[i], rootId);
      await _saveBaseline();
      _progress('Syncing', i + 1, total);
    }

    await _saveBaseline();
    final DateTime now = DateTime.now();
    final SyncResult result = SyncResult(
      finishedAt: now,
      uploaded: _uploaded,
      downloaded: _downloaded,
      deletedLocally: _deletedLocally,
      deletedRemotely: _deletedRemotely,
      foldersCreated: _foldersCreated,
      conflicts: _conflicts,
      checked:
          _localFiles.length +
          _remoteFiles.length +
          _localDirs.length +
          _remoteDirs.length,
      warnings: List<String>.unmodifiable(_warnings),
    );
    await prefs.setString(AppConfig.prefLastSync, now.toIso8601String());
    await prefs.setString(AppConfig.prefLastStatus, result.summary);
    _emit('Sync complete: ${result.summary}');
    return result;
  }

  Future<void> _saveBaseline() async {
    await prefs.setString(
      BaselineCodec.keyFor(_accountEmail, _treeUri),
      BaselineCodec.encode(_baseline),
    );
  }

  void _resetCounters() {
    _uploaded = 0;
    _downloaded = 0;
    _deletedLocally = 0;
    _deletedRemotely = 0;
    _foldersCreated = 0;
    _conflicts = 0;
    _warnings.clear();
    _remoteDirIds.clear();
    _localDirs.clear();
    _remoteDirs.clear();
    _localFiles.clear();
    _remoteFiles.clear();
    _baseline = <String, BaselineEntry>{};
  }

  Future<String> _ensureDriveRoot() async {
    final String key =
        '${AppConfig.prefDriveRootPrefix}${_accountEmail.toLowerCase()}';
    final String? stored = prefs.getString(key);
    if (stored != null) {
      try {
        final Object response = await _api.files.get(
          stored,
          $fields: 'id,name,mimeType,trashed',
        );
        if (response is drive.File &&
            response.mimeType == _folderMime &&
            response.trashed != true) {
          return stored;
        }
      } catch (_) {
        // Recreate below.
      }
    }
    final drive.File folder = await _api.files.create(
      drive.File(name: AppConfig.driveRootName, mimeType: _folderMime),
      $fields: 'id,name,mimeType',
    );
    final String id =
        folder.id ??
        (throw StateError('Google Drive did not return a folder id.'));
    await prefs.setString(key, id);
    _emit('Created Drive folder "${AppConfig.driveRootName}".');
    return id;
  }

  Future<void> _indexLocal(String parentPath, int depth) async {
    if (depth > _maxDepth) {
      throw StateError('Local folder nesting exceeds $_maxDepth levels.');
    }
    final List<LocalEntry> children = await saf.listFolder(
      _treeUri,
      parentPath,
    );
    for (final LocalEntry entry in children) {
      if (_totalEntries >= _maxEntries) {
        throw StateError('Too many files (limit $_maxEntries). Sync aborted.');
      }
      if (entry.isDirectory) {
        _localDirs.add(entry.path);
        await _indexLocal(entry.path, depth + 1);
      } else {
        final LocalEntry? existing = _localFiles[entry.path];
        if (existing != null) {
          _warn('Duplicate local path skipped: ${entry.path}');
        } else {
          _localFiles[entry.path] = entry;
        }
      }
    }
  }

  int get _totalEntries =>
      _localFiles.length +
      _remoteFiles.length +
      _localDirs.length +
      _remoteDirs.length;

  Future<void> _indexRemote(
    String parentId,
    String parentPath,
    int depth,
  ) async {
    if (depth > _maxDepth) {
      throw StateError(
        'Google Drive folder nesting exceeds $_maxDepth levels.',
      );
    }
    String? pageToken;
    do {
      final drive.FileList page = await _api.files.list(
        q: "'$parentId' in parents and trashed = false",
        spaces: 'drive',
        pageSize: 1000,
        pageToken: pageToken,
        $fields: _fields,
      );
      for (final drive.File file in page.files ?? <drive.File>[]) {
        final String? name = file.name;
        final String? id = file.id;
        if (name == null || name.isEmpty || id == null) continue;
        final String path = joinPath(parentPath, name);
        if (file.mimeType == _folderMime) {
          _remoteDirs.add(path);
          _remoteDirIds[path] = id;
          await _indexRemote(id, path, depth + 1);
        } else if (file.mimeType?.startsWith(_googleWorkspacePrefix) ?? false) {
          // Native Google Docs/Sheets/Slides have no plain byte content and no
          // stable two-way mapping to a local file. Skipping them keeps the
          // mirror from creating duplicate .docx/.xlsx copies on every sync.
          _warnings.add('Skipped native Google document: $path');
        } else {
          final RemoteEntry? existing = _remoteFiles[path];
          if (existing != null) {
            _warn('Duplicate Drive name skipped: $path');
          } else {
            _remoteFiles[path] = RemoteEntry(
              id: id,
              path: path,
              name: name,
              isDirectory: false,
              size: int.tryParse(file.size ?? '0') ?? 0,
              modified:
                  file.modifiedTime ?? DateTime.fromMillisecondsSinceEpoch(0),
              md5: file.md5Checksum,
            );
          }
        }
      }
      pageToken = page.nextPageToken;
    } while (pageToken != null && pageToken.isNotEmpty);
  }

  List<_Action> _planActions() {
    final List<_Action> actions = <_Action>[];
    final Set<String> paths = <String>{
      ..._localFiles.keys,
      ..._remoteFiles.keys,
      ..._localDirs,
      ..._remoteDirs,
    }..remove('');
    final List<String> sorted = paths.toList()..sort();

    for (final String path in sorted) {
      final LocalEntry? lf = _localFiles[path];
      final RemoteEntry? rf = _remoteFiles[path];
      final bool ld = _localDirs.contains(path);
      final bool rd = _remoteDirs.contains(path);

      if (ld && rd) continue;

      if (ld && rf != null) {
        _warn(
          'Type conflict at "$path" (local folder, Drive file). '
          'Drive file will be kept under a conflict name.',
        );
        actions.add(
          _Action(
            type: _ActionType.renameRemoteFile,
            path: path,
            remote: rf,
            extra: _conflictName(rf.name, 'remote'),
          ),
        );
        continue;
      }
      if (rd && lf != null) {
        _warn(
          'Type conflict at "$path" (local file, Drive folder). '
          'Local file will be copied under a conflict name.',
        );
        actions.add(
          _Action(
            type: _ActionType.copyLocalConflict,
            path: path,
            local: lf,
            extra: _conflictName(lf.name, 'local'),
          ),
        );
        continue;
      }
      if (ld) {
        actions.add(_Action(type: _ActionType.createRemoteDir, path: path));
        continue;
      }
      if (rd) {
        actions.add(_Action(type: _ActionType.createLocalDir, path: path));
        continue;
      }
      if (lf == null && rf != null) {
        final BaselineEntry? baseline = _baseline[path];
        final bool localWasDeleted =
            baseline != null &&
            rf.modifiedMs <= baseline.remoteModifiedMs + _toleranceMs;
        actions.add(
          _Action(
            type: localWasDeleted
                ? _ActionType.deleteRemote
                : _ActionType.download,
            path: path,
            remote: rf,
          ),
        );
        continue;
      }
      if (rf == null && lf != null) {
        final BaselineEntry? baseline = _baseline[path];
        final bool remoteWasDeleted =
            baseline != null &&
            lf.modifiedMs <= baseline.localModifiedMs + _toleranceMs;
        actions.add(
          _Action(
            type: remoteWasDeleted
                ? _ActionType.deleteLocal
                : _ActionType.upload,
            path: path,
            local: lf,
          ),
        );
        continue;
      }
      if (lf != null && rf != null) {
        final BaselineEntry? baseline = _baseline[path];
        if (baseline == null) {
          actions.add(
            _Action(
              type: _preferLocal(lf, rf)
                  ? _ActionType.upload
                  : _ActionType.download,
              path: path,
              local: lf,
              remote: rf,
            ),
          );
          continue;
        }
        final bool localChanged =
            lf.modifiedMs > baseline.localModifiedMs + _toleranceMs;
        final bool remoteChanged =
            rf.modifiedMs > baseline.remoteModifiedMs + _toleranceMs;
        if (!localChanged && !remoteChanged) continue;

        if (localChanged && remoteChanged) {
          _conflicts++;
          _warn(
            'Both copies of "$path" changed since the last sync; '
            '${_conflictPolicy == ConflictPolicy.keepBoth ? 'keeping both' : 'newer timestamp wins'}.',
          );
          if (_conflictPolicy == ConflictPolicy.keepBoth) {
            actions.add(
              _Action(
                type: _ActionType.downloadConflict,
                path: path,
                remote: rf,
                extra: _conflictName(rf.name, 'drive'),
              ),
            );
            actions.add(
              _Action(
                type: _ActionType.uploadConflict,
                path: path,
                local: lf,
                extra: _conflictName(lf.name, 'phone'),
              ),
            );
          }
        }
        actions.add(
          _Action(
            type: _preferLocal(lf, rf)
                ? _ActionType.upload
                : _ActionType.download,
            path: path,
            local: lf,
            remote: rf,
          ),
        );
      }
    }
    return actions;
  }

  int get _toleranceMs => AppConfig.timestampTolerance.inMilliseconds;

  bool _preferLocal(LocalEntry local, RemoteEntry remote) {
    final int difference = local.modifiedMs - remote.modifiedMs;
    if (difference > _toleranceMs) return true;
    if (difference < -_toleranceMs) return false;
    _warn(
      'Timestamps are effectively equal for "${local.path}"; keeping the phone copy.',
    );
    return true;
  }

  Future<void> _apply(_Action action, String rootId) async {
    switch (action.type) {
      case _ActionType.createRemoteDir:
        await _ensureRemoteDir(action.path, rootId, create: true);
        _foldersCreated++;
        _emit('Created Drive folder ${action.path}');
      case _ActionType.createLocalDir:
        await _ensureLocalDir(action.path, create: true);
        _foldersCreated++;
        _emit('Created local folder ${action.path}');
      case _ActionType.upload:
        await _upload(action.local!, action.remote, rootId);
      case _ActionType.download:
        await _download(action.remote!, action.path);
      case _ActionType.deleteRemote:
        await _api.files.delete(action.remote!.id);
        _baseline.remove(action.path);
        _deletedRemotely++;
        _emit('Deleted from Drive: ${action.path}');
      case _ActionType.deleteLocal:
        await saf.deleteEntry(_treeUri, action.path);
        _baseline.remove(action.path);
        _deletedLocally++;
        _emit('Deleted from phone: ${action.path}');
      case _ActionType.renameRemoteFile:
        final String newName = action.extra!;
        await _api.files.update(
          drive.File(name: newName),
          action.remote!.id,
          $fields: 'id,name',
        );
        _warn('Renamed Drive file to "$newName" to resolve a type conflict.');
      case _ActionType.copyLocalConflict:
        final String newPath = joinPath(dirname(action.path), action.extra!);
        await saf.copyLocalFile(_treeUri, action.path, newPath);
        _warn('Copied local file to "$newPath" to resolve a type conflict.');
      case _ActionType.downloadConflict:
        final String newPath = joinPath(dirname(action.path), action.extra!);
        await _download(action.remote!, newPath);
      case _ActionType.uploadConflict:
        final String newPath = joinPath(dirname(action.path), action.extra!);
        final String conflictParentId = await _ensureRemoteDir(
          dirname(newPath),
          rootId,
          create: true,
        );
        final drive.File created = await _uploadFile(
          action.local!,
          newPath,
          conflictParentId,
          null,
        );
        _recordRemoteBaseline(newPath, created, action.local!.modifiedMs);
    }
  }

  Future<void> _upload(
    LocalEntry local,
    RemoteEntry? existing,
    String rootId,
  ) async {
    final String parentId = await _ensureRemoteDir(
      dirname(local.path),
      rootId,
      create: true,
    );
    final drive.File result = await _uploadFile(
      local,
      local.path,
      parentId,
      existing,
    );
    _recordRemoteBaseline(local.path, result, local.modifiedMs);
    _uploaded++;
    _emit('Uploaded ${local.path}');
  }

  Future<drive.File> _uploadFile(
    LocalEntry local,
    String remotePath,
    String parentId,
    RemoteEntry? existing,
  ) async {
    final String tempPath = await saf.copyToCache(_treeUri, local.path);
    final File tempFile = File(tempPath);
    try {
      final length = local.size > 0 ? local.size : await tempFile.length();
      final drive.Media media = drive.Media(tempFile.openRead(), length);
      final drive.File metadata = drive.File(
        name: basename(remotePath),
        modifiedTime: DateTime.fromMillisecondsSinceEpoch(local.modifiedMs),
        parents: existing == null ? <String>[parentId] : null,
      );
      if (existing != null) {
        return await _api.files.update(
          metadata,
          existing.id,
          uploadMedia: media,
          uploadOptions: _uploadOptions,
          $fields: _createdFields,
        );
      }
      return await _api.files.create(
        metadata,
        uploadMedia: media,
        uploadOptions: _uploadOptions,
        $fields: _createdFields,
      );
    } finally {
      if (tempFile.existsSync()) {
        try {
          tempFile.deleteSync();
        } catch (_) {}
      }
    }
  }

  Future<void> _download(RemoteEntry remote, String localPath) async {
    final Directory cacheDir = await getTemporaryDirectory();
    final Directory transfer = Directory(
      '${cacheDir.path}${Platform.pathSeparator}drive_sync_transfer',
    )..createSync(recursive: true);
    final File tempFile = File(
      '${transfer.path}${Platform.pathSeparator}dl_${DateTime.now().microsecondsSinceEpoch}_${remote.id}',
    );
    try {
      final Object response = await _api.files.get(
        remote.id,
        downloadOptions: drive.DownloadOptions.fullMedia,
      );
      if (response is! drive.Media) {
        throw StateError(
          'Google Drive did not return file content for ${remote.path}.',
        );
      }
      final IOSink sink = tempFile.openWrite();
      await response.stream.forEach(sink.add);
      await sink.flush();
      await sink.close();

      await _ensureLocalDir(dirname(localPath), create: true);
      await saf.writeFromCache(
        uri: _treeUri,
        path: localPath,
        sourcePath: tempFile.path,
        modifiedMs: remote.modifiedMs,
      );
      _baseline[localPath] = BaselineEntry(
        remoteId: remote.id,
        remoteModifiedMs: remote.modifiedMs,
        localModifiedMs: remote.modifiedMs,
        md5: remote.md5,
      );
      _downloaded++;
      _emit('Downloaded ${remote.path}');
    } finally {
      if (tempFile.existsSync()) {
        try {
          tempFile.deleteSync();
        } catch (_) {}
      }
    }
  }

  void _recordRemoteBaseline(
    String path,
    drive.File created,
    int localModifiedMs,
  ) {
    _baseline[path] = BaselineEntry(
      remoteId: created.id ?? '',
      remoteModifiedMs:
          (created.modifiedTime?.millisecondsSinceEpoch ?? localModifiedMs),
      localModifiedMs: localModifiedMs,
      md5: created.md5Checksum,
    );
  }

  Future<String> _ensureRemoteDir(
    String path,
    String rootId, {
    required bool create,
  }) async {
    if (path.isEmpty) return rootId;
    final String? known = _remoteDirIds[path];
    if (known != null) return known;

    String parentId = rootId;
    String current = '';
    for (final String part in path.split('/')) {
      current = joinPath(current, part);
      final String? existingId = _remoteDirIds[current];
      if (existingId != null) {
        parentId = existingId;
        continue;
      }
      if (!create) {
        throw StateError('Remote folder $current does not exist.');
      }
      final drive.File folder = await _api.files.create(
        drive.File(
          name: part,
          mimeType: _folderMime,
          parents: <String>[parentId],
        ),
        $fields: 'id,name',
      );
      parentId =
          folder.id ??
          (throw StateError('Google Drive did not return a folder id.'));
      _remoteDirIds[current] = parentId;
      _remoteDirs.add(current);
    }
    return parentId;
  }

  Future<void> _ensureLocalDir(String path, {required bool create}) async {
    if (path.isEmpty) return;
    String current = '';
    for (final String part in path.split('/')) {
      current = joinPath(current, part);
      if (_localDirs.contains(current)) continue;
      if (!create) {
        throw StateError('Local folder $current does not exist.');
      }
      await saf.createDirectory(_treeUri, current);
      _localDirs.add(current);
    }
  }

  String _conflictName(String name, String tag) {
    final DateTime now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final String stamp =
        '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}${two(now.second)}';
    final int dot = name.lastIndexOf('.');
    if (dot > 0) {
      return '${name.substring(0, dot)} ($tag $stamp)${name.substring(dot)}';
    }
    return '$name ($tag $stamp)';
  }

  void _progress(String stage, int done, int total) =>
      onProgress?.call(SyncProgress(stage, done, total));

  void _emit(String message) {
    onLog?.call(message, isError: false);
    unawaited(_appendLog(message, false));
  }

  void _warn(String message) {
    _warnings.add(message);
    onLog?.call(message, isError: true);
    unawaited(_appendLog(message, true));
  }

  Future<void> _appendLog(String message, bool isError) async {
    try {
      final List<SyncLogEntry> entries = readLog(prefs);
      entries.insert(
        0,
        SyncLogEntry(time: DateTime.now(), message: message, isError: isError),
      );
      if (entries.length > AppConfig.maxLogEntries) {
        entries.removeRange(AppConfig.maxLogEntries, entries.length);
      }
      await prefs.setString(
        AppConfig.prefLog,
        jsonEncode(entries.map((SyncLogEntry e) => e.toJson()).toList()),
      );
    } catch (_) {}
  }

  static List<SyncLogEntry> readLog(SharedPreferences prefs) {
    final String? raw = prefs.getString(AppConfig.prefLog);
    if (raw == null || raw.isEmpty) return <SyncLogEntry>[];
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return <SyncLogEntry>[];
      return decoded
          .whereType<Map<String, dynamic>>()
          .map(SyncLogEntry.fromJson)
          .toList();
    } catch (_) {
      return <SyncLogEntry>[];
    }
  }

  static String _describe(Object error) {
    final String text = error.toString();
    if (text.length > 400) return text.substring(0, 400);
    return text;
  }
}

enum _ActionType {
  createRemoteDir,
  createLocalDir,
  upload,
  download,
  deleteRemote,
  deleteLocal,
  renameRemoteFile,
  copyLocalConflict,
  downloadConflict,
  uploadConflict,
}

class _Action {
  final _ActionType type;
  final String path;
  final LocalEntry? local;
  final RemoteEntry? remote;
  final String? extra;

  const _Action({
    required this.type,
    required this.path,
    this.local,
    this.remote,
    this.extra,
  });
}

/// Path helpers that work with the forward-slash paths used by both the
/// native SAF bridge and Google Drive.
String joinPath(String parent, String name) =>
    parent.isEmpty ? name : '$parent/$name';

String dirname(String path) {
  final int slash = path.lastIndexOf('/');
  return slash < 0 ? '' : path.substring(0, slash);
}

String basename(String path) {
  final int slash = path.lastIndexOf('/');
  return slash < 0 ? path : path.substring(slash + 1);
}
