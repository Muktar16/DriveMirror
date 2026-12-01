import 'dart:async';

import 'package:flutter/services.dart';

import 'config.dart';
import 'models.dart';

/// Dart facade for the native Android Storage Access Framework bridge.
///
/// All local file access goes through the native side because Android scoped
/// storage does not give Dart a real filesystem path for a picked tree URI.
class SafLocalFiles {
  SafLocalFiles({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(AppConfig.methodChannelName);

  final MethodChannel _channel;

  Future<Map<String, dynamic>?> pickFolder() async {
    final Object? result = await _channel.invokeMethod<Object?>('pickFolder');
    if (result == null) return null;
    return _asMap(result);
  }

  Future<Map<String, dynamic>?> getFolder() async {
    final Object? result = await _channel.invokeMethod<Object?>('getFolder');
    if (result == null) return null;
    return _asMap(result);
  }

  Future<void> clearFolder() => _channel.invokeMethod<void>('clearFolder');

  Future<List<LocalEntry>> listFolder(String uri, String relativePath) async {
    final Object? result = await _channel.invokeMethod<Object?>(
      'listFolder',
      <String, dynamic>{'uri': uri, 'path': relativePath},
    );
    final List<Object?> list = (result as List<Object?>?) ?? const <Object?>[];
    return list
        .map((Object? item) => LocalEntry.fromJson(_asMap(item!)))
        .toList(growable: false);
  }

  /// Copies a local document into the app cache and returns the temp path.
  /// The caller must delete the returned file when finished.
  Future<String> copyToCache(String uri, String path) async {
    final Object? result = await _channel.invokeMethod<Object?>(
      'copyToCache',
      <String, dynamic>{'uri': uri, 'path': path},
    );
    return result as String;
  }

  /// Writes a cached temp file into the picked tree, then deletes the temp file.
  Future<void> writeFromCache({
    required String uri,
    required String path,
    required String sourcePath,
    required int modifiedMs,
  }) => _channel.invokeMethod<void>('writeFromCache', <String, dynamic>{
    'uri': uri,
    'path': path,
    'source': sourcePath,
    'modifiedMs': modifiedMs,
  });

  Future<void> createDirectory(String uri, String path) =>
      _channel.invokeMethod<void>('createDirectory', <String, dynamic>{
        'uri': uri,
        'path': path,
      });

  Future<void> deleteEntry(String uri, String path) =>
      _channel.invokeMethod<void>('deleteEntry', <String, dynamic>{
        'uri': uri,
        'path': path,
      });

  /// Creates a copy of a local file at another path inside the picked tree.
  Future<void> copyLocalFile(String uri, String fromPath, String toPath) =>
      _channel.invokeMethod<void>('copyLocalFile', <String, dynamic>{
        'uri': uri,
        'from': fromPath,
        'to': toPath,
      });

  static Map<String, dynamic> _asMap(Object value) =>
      (value as Map).cast<String, dynamic>();
}
