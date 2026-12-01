import 'package:flutter/foundation.dart';

/// Static configuration and SharedPreferences key names.
abstract final class AppConfig {
  static const String appName = 'DriveMirror';

  /// Full Drive scope is used so files added to the "Drive Sync" folder from
  /// the Drive website (or another device) are visible to the sync engine.
  /// The app only ever lists/creates files inside its own root folder.
  static const String driveScope = 'https://www.googleapis.com/auth/drive';

  static const String driveRootName = 'Drive Sync';

  /// Can be supplied at build time with:
  /// `--dart-define=GOOGLE_SERVER_CLIENT_ID=xxxx.apps.googleusercontent.com`
  /// It can also be entered in the app's Settings screen.
  static const String dartDefinedServerClientId = String.fromEnvironment(
    'GOOGLE_SERVER_CLIENT_ID',
    defaultValue: '',
  );

  static const String prefTreeUri = 'local_tree_uri';
  static const String prefServerClientId = 'google_server_client_id';
  static const String prefDriveRootPrefix = 'drive_root_v1_';
  static const String prefBaselinePrefix = 'baseline_v1_';
  static const String prefAutoSync = 'auto_sync_enabled';
  static const String prefIntervalMinutes = 'sync_interval_minutes';
  static const String prefConflictPolicy = 'conflict_policy';
  static const String prefLastSync = 'last_sync_iso';
  static const String prefLastStatus = 'last_status';
  static const String prefLog = 'sync_log_v1';
  static const String prefAuthMode = 'auth_mode';
  static const String prefTokenClientId = 'token_client_id';
  static const String prefTokenClientSecret = 'token_client_secret';
  static const String prefTokenRefreshToken = 'token_refresh_token';

  static const String authModeGoogle = 'google';
  static const String authModeToken = 'token';

  static const String methodChannelName = 'com.example.drivesync/saf';

  /// Identity used when registering the Android OAuth client in Google Cloud.
  /// This is public certificate metadata, not a credential.
  static const String androidPackageName = 'com.example.drivesync';
  static const String androidDebugSha1 =
      '1C:38:69:EC:A9:FC:59:B2:23:B1:E4:99:07:DF:1B:E2:CE:DB:37:A0';

  /// Google Cloud Console links used by the in-app setup guide.
  static const String cloudConsoleUrl = 'https://console.cloud.google.com/';
  static const String cloudProjectCreateUrl =
      'https://console.cloud.google.com/projectcreate';
  static const String driveApiEnableUrl =
      'https://console.cloud.google.com/apis/library/drive.googleapis.com';
  static const String oauthConsentUrl =
      'https://console.cloud.google.com/apis/credentials/consent';
  static const String oauthCredentialsUrl =
      'https://console.cloud.google.com/apis/credentials';
  static const String oauthPlaygroundUrl =
      'https://developers.google.com/oauthplayground/';

  static const int defaultIntervalMinutes = 15;
  static const int maxLogEntries = 120;

  /// Two files whose timestamps differ by less than this are considered equal.
  /// Android SAF timestamps often have only second precision while Drive
  /// stores milliseconds, so a small tolerance avoids needless re-uploads.
  static const Duration timestampTolerance = Duration(milliseconds: 1500);

  static bool get isDebug {
    bool value = false;
    assert(() {
      value = true;
      return true;
    }());
    return value || kDebugMode;
  }
}
