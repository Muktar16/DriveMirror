import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import 'config.dart';
import 'google_drive.dart';
import 'saf_local.dart';
import 'sync_engine.dart';
import 'token_auth.dart';

const String backgroundTaskName = 'com.example.drivesync.sync';
const String backgroundUniqueName = 'drive-sync-periodic';

/// Entry point called by WorkManager in a background Flutter isolate.
@pragma('vm:entry-point')
void driveSyncBackgroundDispatcher() {
  WidgetsFlutterBinding.ensureInitialized();
  Workmanager().executeTask((
    String taskName,
    Map<String, dynamic>? inputData,
  ) async {
    if (taskName != backgroundTaskName && taskName != backgroundUniqueName) {
      return true;
    }
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    try {
      // The picked folder is stored by the native SAF plugin. The plugin is
      // auto-registered into WorkManager's background FlutterEngine, so it is
      // available here just as it is in the UI isolate.
      final SafLocalFiles saf = SafLocalFiles();
      final Map<String, dynamic>? folder = await saf.getFolder();
      final String? treeUri = folder?['uri'] as String?;
      if (treeUri == null) {
        await prefs.setString(
          AppConfig.prefLastStatus,
          'Background sync skipped: no local folder is configured.',
        );
        return false;
      }

      final String authMode =
          prefs.getString(AppConfig.prefAuthMode) ?? AppConfig.authModeGoogle;
      final DriveSession session;

      if (authMode == AppConfig.authModeToken) {
        final String clientId =
            prefs.getString(AppConfig.prefTokenClientId) ?? '';
        final String secret =
            prefs.getString(AppConfig.prefTokenClientSecret) ?? '';
        final String refresh =
            prefs.getString(AppConfig.prefTokenRefreshToken) ?? '';
        if (clientId.isEmpty || secret.isEmpty || refresh.isEmpty) {
          await prefs.setString(
            AppConfig.prefLastStatus,
            'Background sync skipped: token is not configured.',
          );
          return false;
        }
        session = await TokenAuthService().session(
          TokenConfig(
            clientId: clientId,
            clientSecret: secret,
            refreshToken: refresh,
          ),
        );
      } else {
        final String? clientId =
            prefs.getString(AppConfig.prefServerClientId) ??
            (AppConfig.dartDefinedServerClientId.isEmpty
                ? null
                : AppConfig.dartDefinedServerClientId);
        if (clientId == null || clientId.isEmpty) {
          await prefs.setString(
            AppConfig.prefLastStatus,
            'Background sync skipped: Google client ID is not configured.',
          );
          return false;
        }
        final GoogleAuthService auth = GoogleAuthService();
        await auth.initialize(clientId);
        final account = await auth.restoreUser();
        if (account == null) {
          await prefs.setString(
            AppConfig.prefLastStatus,
            'Background sync skipped: Google account is not signed in.',
          );
          return false;
        }
        session = await auth.driveSession(account);
      }

      final SyncEngine engine = SyncEngine(saf: saf, prefs: prefs);
      await engine.sync(treeUri: treeUri, session: session);
      return true;
    } catch (error) {
      await prefs.setString(
        AppConfig.prefLastStatus,
        'Background sync failed: ${error.toString()}',
      );
      return false;
    }
  });
}

/// Enables, updates or cancels the periodic background sync.
Future<void> configureBackgroundSync({
  required bool enabled,
  required int intervalMinutes,
}) async {
  if (!enabled) {
    await Workmanager().cancelByUniqueName(backgroundUniqueName);
    return;
  }
  final int minutes = intervalMinutes.clamp(15, 24 * 60);
  await Workmanager().registerPeriodicTask(
    backgroundUniqueName,
    backgroundTaskName,
    frequency: Duration(minutes: minutes),
    constraints: Constraints(networkType: NetworkType.connected),
    existingWorkPolicy: ExistingPeriodicWorkPolicy.replace,
    foregroundServiceConfig: ForegroundServiceConfig(
      notificationTitle: AppConfig.appName,
      notificationText: 'Syncing your files with Google Drive…',
    ),
  );
}
