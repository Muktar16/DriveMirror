import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'background.dart';
import 'config.dart';
import 'google_drive.dart';
import 'models.dart';
import 'saf_local.dart';
import 'sync_engine.dart';
import 'token_auth.dart';

class DriveSyncApp extends StatefulWidget {
  const DriveSyncApp({super.key});

  @override
  State<DriveSyncApp> createState() => _DriveSyncAppState();
}

class _DriveSyncAppState extends State<DriveSyncApp> {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  int _tab = 0;
  SharedPreferences? _prefs;
  late final SafLocalFiles _saf;
  late final GoogleAuthService _auth;
  late final TokenAuthService _tokenAuth;

  Map<String, dynamic>? _folder;
  GoogleSignInAccount? _user;
  TokenConfig? _tokenConfig;
  String _authMode = AppConfig.authModeGoogle;
  String _accountLabel = '';
  bool _driveAuthorized = false;
  bool _syncing = false;
  SyncProgress? _progress;
  String _status = 'Initializing…';
  List<SyncLogEntry> _log = const <SyncLogEntry>[];

  @override
  void initState() {
    super.initState();
    _saf = SafLocalFiles();
    _auth = GoogleAuthService();
    _tokenAuth = TokenAuthService();
    _initialize();
  }

  Future<void> _initialize() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      _prefs = prefs;
      _authMode =
          prefs.getString(AppConfig.prefAuthMode) ?? AppConfig.authModeGoogle;
      String accountLabel = '';
      bool authorized = false;

      if (_authMode == AppConfig.authModeToken) {
        _tokenConfig = _readTokenConfig(prefs);
        if (_tokenConfig != null) {
          try {
            final DriveSession session = await _tokenAuth.session(
              _tokenConfig!,
            );
            accountLabel = session.email;
            authorized = true;
          } catch (_) {
            accountLabel = 'Token needs to be refreshed';
          }
        }
      } else {
        final String? clientId =
            prefs.getString(AppConfig.prefServerClientId) ??
            (AppConfig.dartDefinedServerClientId.isEmpty
                ? null
                : AppConfig.dartDefinedServerClientId);
        if (clientId != null && clientId.isNotEmpty) {
          await _auth.initialize(clientId);
          final GoogleSignInAccount? user = await _auth.restoreUser();
          if (user != null) {
            try {
              final DriveSession session = await _auth.driveSession(user);
              accountLabel = session.email;
              authorized = true;
            } catch (_) {}
          }
        }
      }

      final Map<String, dynamic>? folder = await _saf.getFolder();
      if (!mounted) return;
      setState(() {
        _user = _auth.currentUser;
        _accountLabel = accountLabel;
        _driveAuthorized = authorized;
        _folder = folder;
        _status =
            prefs.getString(AppConfig.prefLastStatus) ??
            'Choose a local folder and connect Google Drive to begin.';
        _log = SyncEngine.readLog(prefs);
      });
      await _applyStoredBackgroundSetting();
    } catch (error) {
      if (mounted) setState(() => _status = 'Initialization error: $error');
    }
  }

  TokenConfig? _readTokenConfig(SharedPreferences prefs) {
    final String clientId = prefs.getString(AppConfig.prefTokenClientId) ?? '';
    final String secret =
        prefs.getString(AppConfig.prefTokenClientSecret) ?? '';
    final String refresh =
        prefs.getString(AppConfig.prefTokenRefreshToken) ?? '';
    if (clientId.isEmpty || secret.isEmpty || refresh.isEmpty) return null;
    return TokenConfig(
      clientId: clientId,
      clientSecret: secret,
      refreshToken: refresh,
    );
  }

  Future<void> _applyStoredBackgroundSetting() async {
    final SharedPreferences? prefs = _prefs;
    if (prefs == null) return;
    await configureBackgroundSync(
      enabled: prefs.getBool(AppConfig.prefAutoSync) ?? false,
      intervalMinutes:
          prefs.getInt(AppConfig.prefIntervalMinutes) ??
          AppConfig.defaultIntervalMinutes,
    );
  }

  Future<void> _pickFolder() async {
    try {
      final Map<String, dynamic>? folder = await _saf.pickFolder();
      if (!mounted) return;
      if (folder == null) {
        _notify('Folder selection cancelled.');
        return;
      }
      setState(() {
        _folder = folder;
        _status = 'Local folder selected: ${folder['name'] ?? 'folder'}';
      });
    } catch (error) {
      _notify('Could not select folder: $error');
    }
  }

  Future<void> _connectDrive() async {
    final SharedPreferences? prefs = _prefs;
    if (prefs == null) return;

    if (_authMode == AppConfig.authModeToken) {
      await _connectWithToken();
      return;
    }

    final String? clientId =
        prefs.getString(AppConfig.prefServerClientId) ??
        (AppConfig.dartDefinedServerClientId.isEmpty
            ? null
            : AppConfig.dartDefinedServerClientId);
    final bool hasToken = _readTokenConfig(prefs) != null;

    // Nothing configured yet: offer the easiest path first.
    if ((clientId == null || clientId.isEmpty) && !hasToken) {
      await _showSetupChoice();
      return;
    }

    // Token is configured but mode is still Google - use it.
    if ((clientId == null || clientId.isEmpty) && hasToken) {
      await prefs.setString(AppConfig.prefAuthMode, AppConfig.authModeToken);
      if (mounted) setState(() => _authMode = AppConfig.authModeToken);
      await _connectWithToken();
      return;
    }

    try {
      final GoogleSignInAccount user = await _auth.signIn(
        serverClientId: clientId,
      );
      final DriveSession session = await _auth.driveSession(
        user,
        interactive: true,
      );
      if (!mounted) return;
      setState(() {
        _user = user;
        _accountLabel = session.email;
        _driveAuthorized = true;
        _status = 'Connected as ${session.email}. Drive access granted.';
      });
    } catch (error) {
      _notify('Google sign-in failed: $error');
    }
  }

  Future<void> _showSetupChoice() async {
    final NavigatorState? navigator = _navigatorKey.currentState;
    if (navigator == null) return;
    final String? choice = await showModalBottomSheet<String>(
      context: navigator.context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (BuildContext context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                'Connect Google Drive',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 8),
              const Text(
                'Choose the easiest setup for you. You can change this later in Settings.',
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: () => Navigator.of(context).pop('token'),
                icon: const Icon(Icons.key),
                label: const Text('Easy setup: paste a refresh token'),
              ),
              const Padding(
                padding: EdgeInsets.only(top: 6, bottom: 12),
                child: Text(
                  'Recommended for personal use. No Android OAuth client or SHA-1. '
                  'Generate one token in Google OAuth Playground and paste it.',
                  style: TextStyle(fontSize: 12),
                ),
              ),
              OutlinedButton.icon(
                onPressed: () => Navigator.of(context).pop('google'),
                icon: const Icon(Icons.login),
                label: const Text('Google Sign-In setup'),
              ),
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text(
                  'Requires creating Android + Web OAuth clients in Google Cloud Console.',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (choice == 'token') {
      await _openTokenSetup();
    } else if (choice == 'google') {
      await _openSetupGuide();
    }
  }

  Future<void> _connectWithToken() async {
    final TokenConfig? config = _tokenConfig ?? _readTokenConfig(_prefs!);
    if (config == null) {
      await _openTokenSetup();
      return;
    }
    try {
      final DriveSession session = await _tokenAuth.session(config);
      if (!mounted) return;
      setState(() {
        _tokenConfig = config;
        _accountLabel = session.email;
        _driveAuthorized = true;
        _status = 'Connected as ${session.email} using a refresh token.';
      });
    } catch (error) {
      _notify('Token sign-in failed: $error');
    }
  }

  /// Opens the guided Google Cloud setup instead of expecting the user to know
  /// where to go. The guide returns the client ID when the user taps Continue.
  Future<void> _openSetupGuide() async {
    final SharedPreferences? prefs = _prefs;
    final String initialClientId =
        prefs?.getString(AppConfig.prefServerClientId) ??
        AppConfig.dartDefinedServerClientId;
    final NavigatorState? navigator = _navigatorKey.currentState;
    if (navigator == null) return;
    final String? saved = await navigator.push<String>(
      MaterialPageRoute<String>(
        builder: (_) => _SetupGuidePage(
          initialClientId: initialClientId,
          onOpenTokenSetup: _openTokenSetup,
        ),
      ),
    );
    if (saved == null || saved.trim().isEmpty || prefs == null || !mounted) {
      return;
    }
    await prefs.setString(AppConfig.prefAuthMode, AppConfig.authModeGoogle);
    await prefs.setString(AppConfig.prefServerClientId, saved.trim());
    setState(() {
      _authMode = AppConfig.authModeGoogle;
      _accountLabel = '';
      _driveAuthorized = false;
      _tab = 0;
    });
    _notify('Client ID saved. Tap Connect Google Drive to sign in.');
  }

  Future<void> _openTokenSetup() async {
    final SharedPreferences? prefs = _prefs;
    final NavigatorState? navigator = _navigatorKey.currentState;
    if (prefs == null || navigator == null) return;
    final TokenConfig? saved = await navigator.push<TokenConfig?>(
      MaterialPageRoute<TokenConfig?>(
        builder: (_) => _TokenSetupPage(initial: _tokenConfig),
      ),
    );
    if (saved == null || !mounted) return;
    await prefs.setString(AppConfig.prefAuthMode, AppConfig.authModeToken);
    await prefs.setString(AppConfig.prefTokenClientId, saved.clientId.trim());
    await prefs.setString(
      AppConfig.prefTokenClientSecret,
      saved.clientSecret.trim(),
    );
    await prefs.setString(
      AppConfig.prefTokenRefreshToken,
      saved.refreshToken.trim(),
    );
    setState(() {
      _authMode = AppConfig.authModeToken;
      _tokenConfig = saved;
      _accountLabel = '';
      _driveAuthorized = false;
      _tab = 0;
    });
    _notify('Token saved. Verifying…');
    await _connectWithToken();
  }

  Future<void> _useGoogleSignIn() async {
    final SharedPreferences? prefs = _prefs;
    if (prefs == null) return;
    await prefs.setString(AppConfig.prefAuthMode, AppConfig.authModeGoogle);
    setState(() {
      _authMode = AppConfig.authModeGoogle;
      _accountLabel = '';
      _driveAuthorized = false;
      _tab = 0;
    });
    _notify('Switched to Google Sign-In. Tap Connect Google Drive.');
  }

  Future<void> _syncNow() async {
    final SharedPreferences? prefs = _prefs;
    if (prefs == null || _folder == null || _accountLabel.isEmpty) {
      _notify('Select a folder and connect Google Drive first.');
      return;
    }
    final String uri = _folder!['uri'] as String;
    setState(() {
      _syncing = true;
      _progress = null;
      _status = 'Syncing…';
    });
    try {
      final DriveSession session;
      if (_authMode == AppConfig.authModeToken) {
        session = await _tokenAuth.session(_tokenConfig!);
      } else {
        final GoogleSignInAccount? user = _user;
        if (user == null) {
          throw StateError('Google account is not signed in. Reconnect Drive.');
        }
        session = _driveAuthorized
            ? await _auth.driveSession(user)
            : await _auth.driveSession(user, interactive: true);
        if (session.email.toLowerCase() != user.email.toLowerCase()) {
          throw StateError(
            'The signed-in Google account changed. Reconnect Drive.',
          );
        }
      }
      final SyncEngine engine = SyncEngine(
        saf: _saf,
        prefs: prefs,
        onProgress: (SyncProgress value) {
          if (mounted) setState(() => _progress = value);
        },
        onLog: (String message, {bool isError = false}) {
          if (mounted) {
            setState(() => _log = SyncEngine.readLog(prefs));
          }
        },
      );
      final SyncResult result = await engine.sync(
        treeUri: uri,
        session: session,
      );
      if (!mounted) return;
      setState(() {
        _driveAuthorized = true;
        _accountLabel = session.email;
        _status = result.summary;
        _log = SyncEngine.readLog(prefs);
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _status = 'Sync failed: $error');
      _notify('Sync failed. See status for details.');
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _signOut() async {
    final SharedPreferences? prefs = _prefs;
    await _auth.disconnect();
    if (prefs != null) {
      await prefs.remove(AppConfig.prefTokenClientId);
      await prefs.remove(AppConfig.prefTokenClientSecret);
      await prefs.remove(AppConfig.prefTokenRefreshToken);
    }
    if (!mounted) return;
    setState(() {
      _user = null;
      _tokenConfig = null;
      _accountLabel = '';
      _driveAuthorized = false;
      _status = 'Google Drive disconnected.';
    });
  }

  void _notify(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: _navigatorKey,
      title: AppConfig.appName,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        useMaterial3: true,
        brightness: Brightness.light,
      ),
      home: Scaffold(
        appBar: AppBar(
          title: const Text(AppConfig.appName),
          actions: <Widget>[
            IconButton(
              tooltip: 'Refresh status',
              onPressed: _initialize,
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        body: SafeArea(
          child: IndexedStack(
            index: _tab,
            children: <Widget>[
              _buildHome(),
              _buildActivity(),
              _buildSettings(),
            ],
          ),
        ),
        bottomNavigationBar: NavigationBar(
          selectedIndex: _tab,
          onDestinationSelected: (int index) => setState(() => _tab = index),
          destinations: const <NavigationDestination>[
            NavigationDestination(icon: Icon(Icons.sync), label: 'Sync'),
            NavigationDestination(icon: Icon(Icons.history), label: 'Activity'),
            NavigationDestination(
              icon: Icon(Icons.settings),
              label: 'Settings',
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHome() {
    final SharedPreferences? prefs = _prefs;
    final String? folderName = _folder?['name'] as String?;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _statusRow(
                  Icons.folder,
                  'Local folder',
                  folderName ?? 'Not selected',
                  folderName != null,
                ),
                const SizedBox(height: 12),
                _statusRow(
                  Icons.account_circle,
                  'Google account',
                  _accountLabel.isEmpty ? 'Not connected' : _accountLabel,
                  _accountLabel.isNotEmpty,
                ),
                const SizedBox(height: 12),
                _statusRow(
                  Icons.cloud_done,
                  'Drive access',
                  _driveAuthorized ? 'Granted' : 'Not granted',
                  _driveAuthorized,
                ),
                const SizedBox(height: 12),
                _statusRow(
                  Icons.schedule,
                  'Automatic sync',
                  (prefs?.getBool(AppConfig.prefAutoSync) ?? false)
                      ? 'Every ${prefs?.getInt(AppConfig.prefIntervalMinutes) ?? AppConfig.defaultIntervalMinutes} min'
                      : 'Off',
                  prefs?.getBool(AppConfig.prefAutoSync) ?? false,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  _syncing ? (_progress?.stage ?? 'Working…') : 'Last status',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Text(_status),
                if (_syncing) ...<Widget>[
                  const SizedBox(height: 12),
                  LinearProgressIndicator(
                    value: (_progress != null && _progress!.total > 0)
                        ? _progress!.done / _progress!.total
                        : null,
                  ),
                  if (_progress != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        '${_progress!.done}/${_progress!.total} operations',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: _syncing ? null : _syncNow,
          icon: const Icon(Icons.sync),
          label: const Text('Sync now'),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: _syncing ? null : _pickFolder,
          icon: const Icon(Icons.folder_open),
          label: Text(
            folderName == null ? 'Choose local folder' : 'Change local folder',
          ),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: _syncing ? null : _connectDrive,
          icon: const Icon(Icons.login),
          label: Text(
            _accountLabel.isEmpty
                ? 'Connect Google Drive'
                : 'Reconnect Google Drive',
          ),
        ),
        const SizedBox(height: 16),
        if (_accountLabel.isEmpty)
          Card(
            color: Theme.of(context).colorScheme.surfaceContainerLow,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    'Quick setup',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'For the easiest personal setup, choose "Easy setup: paste a refresh token" '
                    'after tapping Connect Google Drive. It avoids Android OAuth client and SHA-1.',
                  ),
                ],
              ),
            ),
          )
        else
          Text(
            'Files are mirrored inside a "Drive Sync" folder in your Drive. '
            'Newer modification time wins; deletions are propagated when a file '
            'is missing from one side after a previous successful sync.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
      ],
    );
  }

  Widget _statusRow(IconData icon, String label, String value, bool ok) => Row(
    children: <Widget>[
      Icon(icon, color: ok ? Colors.green : Colors.grey),
      const SizedBox(width: 12),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(label, style: Theme.of(context).textTheme.bodySmall),
            Text(value, style: Theme.of(context).textTheme.bodyMedium),
          ],
        ),
      ),
    ],
  );

  Widget _buildActivity() {
    if (_log.isEmpty) {
      return const Center(child: Text('No sync activity yet.'));
    }
    return Column(
      children: <Widget>[
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: () async {
              await _prefs?.remove(AppConfig.prefLog);
              if (mounted) setState(() => _log = const <SyncLogEntry>[]);
            },
            icon: const Icon(Icons.delete_sweep),
            label: const Text('Clear'),
          ),
        ),
        Expanded(
          child: ListView.separated(
            itemCount: _log.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (BuildContext context, int index) {
              final SyncLogEntry entry = _log[index];
              return ListTile(
                leading: Icon(
                  entry.isError
                      ? Icons.warning_amber
                      : Icons.check_circle_outline,
                  color: entry.isError ? Colors.orange : Colors.green,
                ),
                title: Text(entry.message),
                subtitle: Text(entry.formattedTime),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildSettings() {
    final SharedPreferences? prefs = _prefs;
    return _SettingsPage(
      clientId:
          prefs?.getString(AppConfig.prefServerClientId) ??
          AppConfig.dartDefinedServerClientId,
      authMode: _authMode,
      tokenConfigured: _tokenConfig != null,
      intervalMinutes:
          prefs?.getInt(AppConfig.prefIntervalMinutes) ??
          AppConfig.defaultIntervalMinutes,
      autoSync: prefs?.getBool(AppConfig.prefAutoSync) ?? false,
      conflictPolicy: ConflictPolicyX.fromStorage(
        prefs?.getString(AppConfig.prefConflictPolicy),
      ),
      onSaved:
          (
            String clientId,
            int interval,
            bool auto,
            ConflictPolicy policy,
          ) async {
            final SharedPreferences? p = _prefs;
            if (p == null) return;
            final String? currentClientId = _auth.initializedClientId;
            final bool needsRestart =
                currentClientId != null && currentClientId != clientId.trim();
            await p.setString(AppConfig.prefServerClientId, clientId.trim());
            await p.setInt(AppConfig.prefIntervalMinutes, interval);
            await p.setBool(AppConfig.prefAutoSync, auto);
            await p.setString(
              AppConfig.prefConflictPolicy,
              policy.storageValue,
            );
            if (auto) {
              final PermissionStatus status = await Permission.notification
                  .request();
              if (!status.isGranted && mounted) {
                _notify(
                  'Notification permission is off; background sync may be throttled.',
                );
              }
            }
            await configureBackgroundSync(
              enabled: auto,
              intervalMinutes: interval,
            );
            if (mounted) {
              setState(() {});
              _notify(
                needsRestart
                    ? 'Saved. Restart the app to apply the new client ID.'
                    : 'Settings saved.',
              );
            }
          },
      onSignOut: _signOut,
      onOpenSetupGuide: _openSetupGuide,
      onOpenTokenSetup: _openTokenSetup,
      onUseGoogleSignIn: _useGoogleSignIn,
      onClearFolder: () async {
        await _saf.clearFolder();
        if (mounted) setState(() => _folder = null);
      },
    );
  }
}

class _SettingsPage extends StatefulWidget {
  const _SettingsPage({
    required this.clientId,
    required this.authMode,
    required this.tokenConfigured,
    required this.intervalMinutes,
    required this.autoSync,
    required this.conflictPolicy,
    required this.onSaved,
    required this.onSignOut,
    required this.onOpenSetupGuide,
    required this.onOpenTokenSetup,
    required this.onUseGoogleSignIn,
    required this.onClearFolder,
  });

  final String clientId;
  final String authMode;
  final bool tokenConfigured;
  final int intervalMinutes;
  final bool autoSync;
  final ConflictPolicy conflictPolicy;
  final Future<void> Function(
    String clientId,
    int intervalMinutes,
    bool autoSync,
    ConflictPolicy policy,
  )
  onSaved;
  final Future<void> Function() onSignOut;
  final Future<void> Function() onOpenSetupGuide;
  final Future<void> Function() onOpenTokenSetup;
  final Future<void> Function() onUseGoogleSignIn;
  final Future<void> Function() onClearFolder;

  @override
  State<_SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<_SettingsPage> {
  late final TextEditingController _clientIdController;
  late int _interval;
  late bool _auto;
  late ConflictPolicy _policy;

  static const List<int> _intervals = <int>[15, 30, 60, 180, 360, 720];

  @override
  void initState() {
    super.initState();
    _clientIdController = TextEditingController(text: widget.clientId);
    _interval = widget.intervalMinutes;
    _auto = widget.autoSync;
    _policy = widget.conflictPolicy;
  }

  @override
  void dispose() {
    _clientIdController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(16),
    children: <Widget>[
      Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Text(
                'Sign-in method',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 6),
              Text(
                widget.authMode == AppConfig.authModeToken
                    ? 'Using pasted refresh token (no Android OAuth client '
                          'needed).'
                    : 'Using Google Sign-In (recommended).',
                style: const TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: widget.onOpenTokenSetup,
                icon: const Icon(Icons.key),
                label: Text(
                  widget.tokenConfigured
                      ? 'Edit refresh token setup'
                      : 'Use a refresh token instead',
                ),
              ),
              if (widget.authMode == AppConfig.authModeToken) ...<Widget>[
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: widget.onUseGoogleSignIn,
                  icon: const Icon(Icons.login),
                  label: const Text('Switch back to Google Sign-In'),
                ),
              ],
            ],
          ),
        ),
      ),
      const SizedBox(height: 16),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Text(
                'Google Cloud setup',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 6),
              const Text(
                'Not sure where to find the client ID? Open the guided '
                'step-by-step setup.',
                style: TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: widget.onOpenSetupGuide,
                icon: const Icon(Icons.open_in_new),
                label: const Text('Open setup guide'),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 16),
      const Text(
        'Google web OAuth client ID',
        style: TextStyle(fontWeight: FontWeight.bold),
      ),
      const SizedBox(height: 8),
      TextField(
        controller: _clientIdController,
        keyboardType: TextInputType.url,
        decoration: const InputDecoration(
          border: OutlineInputBorder(),
          hintText: 'xxxxxxx.apps.googleusercontent.com',
          helperText:
              'Create a "Web application" OAuth client in Google Cloud.',
        ),
      ),
      const SizedBox(height: 20),
      SwitchListTile(
        title: const Text('Automatic background sync'),
        subtitle: const Text('Requires network; Android may delay execution.'),
        value: _auto,
        onChanged: (bool value) => setState(() => _auto = value),
      ),
      const SizedBox(height: 8),
      const Text(
        'Sync interval',
        style: TextStyle(fontWeight: FontWeight.bold),
      ),
      DropdownButton<int>(
        value: _intervals.contains(_interval) ? _interval : 15,
        isExpanded: true,
        items: _intervals
            .map(
              (int minutes) => DropdownMenuItem<int>(
                value: minutes,
                child: Text(
                  minutes < 60
                      ? 'Every $minutes minutes'
                      : 'Every ${minutes ~/ 60} hours',
                ),
              ),
            )
            .toList(),
        onChanged: (int? value) {
          if (value != null) setState(() => _interval = value);
        },
      ),
      const SizedBox(height: 20),
      const Text(
        'Conflict policy',
        style: TextStyle(fontWeight: FontWeight.bold),
      ),
      DropdownButton<ConflictPolicy>(
        value: _policy,
        isExpanded: true,
        items: const <DropdownMenuItem<ConflictPolicy>>[
          DropdownMenuItem(
            value: ConflictPolicy.newerWins,
            child: Text('Newer timestamp wins'),
          ),
          DropdownMenuItem(
            value: ConflictPolicy.keepBoth,
            child: Text('Keep both copies'),
          ),
        ],
        onChanged: (ConflictPolicy? value) {
          if (value != null) setState(() => _policy = value);
        },
      ),
      const SizedBox(height: 24),
      FilledButton(
        onPressed: () =>
            widget.onSaved(_clientIdController.text, _interval, _auto, _policy),
        child: const Text('Save settings'),
      ),
      const SizedBox(height: 24),
      OutlinedButton.icon(
        onPressed: widget.onClearFolder,
        icon: const Icon(Icons.folder_off),
        label: const Text('Forget local folder'),
      ),
      const SizedBox(height: 8),
      OutlinedButton.icon(
        onPressed: widget.onSignOut,
        icon: const Icon(Icons.logout),
        label: const Text('Disconnect Google account'),
      ),
      const SizedBox(height: 24),
      const Text(
        'Setup checklist:\n'
        '1. Enable the Google Drive API in Google Cloud.\n'
        '2. Configure the OAuth consent screen and add your account as a test user.\n'
        '3. Create an Android OAuth client for com.example.drivesync using the debug SHA-1.\n'
        '4. Create a Web application OAuth client and paste its client ID above.\n'
        '5. Reinstall the app if you change the signing key or package name.',
        style: TextStyle(height: 1.5),
      ),
    ],
  );
}

/// Guided Google Cloud setup. It opens the exact console pages needed and
/// returns the Web application client ID when the user taps "Save and return".
class _SetupGuidePage extends StatefulWidget {
  const _SetupGuidePage({
    required this.initialClientId,
    required this.onOpenTokenSetup,
  });

  final String initialClientId;
  final VoidCallback onOpenTokenSetup;

  @override
  State<_SetupGuidePage> createState() => _SetupGuidePageState();
}

class _SetupGuidePageState extends State<_SetupGuidePage> {
  late final TextEditingController _clientIdController;

  @override
  void initState() {
    super.initState();
    _clientIdController = TextEditingController(text: widget.initialClientId);
  }

  @override
  void dispose() {
    _clientIdController.dispose();
    super.dispose();
  }

  Future<void> _openUrl(String url) async {
    try {
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open the browser: $error')),
      );
    }
  }

  Future<void> _copy(String value, String label) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('$label copied to clipboard')));
  }

  void _continue() {
    final String value = _clientIdController.text.trim();
    if (value.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Paste the Web application client ID first.'),
        ),
      );
      return;
    }
    Navigator.of(context).pop(value);
  }

  Widget _copyRow(String label, String value) => Row(
    children: <Widget>[
      Expanded(
        child: SelectableText(
          '$label: $value',
          style: const TextStyle(fontSize: 12),
        ),
      ),
      IconButton(
        tooltip: 'Copy $label',
        onPressed: () => _copy(value, label),
        icon: const Icon(Icons.copy, size: 18),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Google Drive setup'),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
      ],
    ),
    bottomNavigationBar: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            TextField(
              controller: _clientIdController,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'Web application client ID',
                hintText: 'xxxxxxx.apps.googleusercontent.com',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: _continue,
              icon: const Icon(Icons.check),
              label: const Text('Save and return'),
            ),
          ],
        ),
      ),
    ),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Text(
          'Follow these steps once. The buttons open the exact Google Cloud '
          'pages you need. You can return here at any time from Settings.',
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        const SizedBox(height: 16),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const Text(
                  'Simpler option: paste a refresh token',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 6),
                const Text(
                  'If Google Cloud setup feels like too much, generate one '
                  'refresh token and paste it instead. No Android OAuth '
                  'client or SHA-1 needed.',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: widget.onOpenTokenSetup,
                  icon: const Icon(Icons.key),
                  label: const Text('Open token setup'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        _GuideStep(
          number: 1,
          title: 'Create or select a project',
          body:
              'Open the Google Cloud Console. Create a new project or select '
              'an existing one for this app.',
          actionLabel: 'Open Cloud Console',
          onOpen: () => _openUrl(AppConfig.cloudConsoleUrl),
        ),
        _GuideStep(
          number: 2,
          title: 'Enable the Google Drive API',
          body:
              'In APIs & Library, search for "Google Drive API" and click '
              'Enable if it is not already enabled.',
          actionLabel: 'Open Drive API page',
          onOpen: () => _openUrl(AppConfig.driveApiEnableUrl),
        ),
        _GuideStep(
          number: 3,
          title: 'Configure the OAuth consent screen',
          body:
              'Choose External (or Internal for Workspace), fill in the '
              'required fields, add your Google account as a Test user, then '
              'save. The full Drive scope is sensitive, so Test user is '
              'required.',
          actionLabel: 'Open consent screen',
          onOpen: () => _openUrl(AppConfig.oauthConsentUrl),
        ),
        _GuideStep(
          number: 4,
          title: 'Create the Android OAuth client',
          body:
              'On the Credentials page, click "+ Create Credentials" → '
              '"OAuth client ID" → Android. Paste the values below, then '
              'Create.',
          actionLabel: 'Open Credentials',
          onOpen: () => _openUrl(AppConfig.oauthCredentialsUrl),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              _copyRow('Package', AppConfig.androidPackageName),
              _copyRow('SHA-1', AppConfig.androidDebugSha1),
            ],
          ),
        ),
        _GuideStep(
          number: 5,
          title: 'Create the Web application OAuth client',
          body:
              'On the same Credentials page, create another OAuth client ID '
              'of type "Web application". Copy its Client ID — it ends in '
              '.apps.googleusercontent.com.',
          actionLabel: 'Open Credentials',
          onOpen: () => _openUrl(AppConfig.oauthCredentialsUrl),
        ),
        _GuideStep(
          number: 6,
          title: 'Paste the client ID',
          body:
              'Paste the Web application Client ID into the field at the '
              'bottom of this screen and tap "Save and return". Then tap '
              '"Connect Google Drive" on the Sync tab.',
          actionLabel: 'Open Credentials again',
          onOpen: () => _openUrl(AppConfig.oauthCredentialsUrl),
        ),
        const SizedBox(height: 8),
        const Text(
          'You do not need the client secret in this app. Keep it in Google '
          'Cloud only. If sign-in fails with error 10, the Android client '
          'SHA-1 or package name does not match this app.',
          style: TextStyle(fontSize: 12, color: Colors.grey),
        ),
        const SizedBox(height: 80),
      ],
    ),
  );
}

class _GuideStep extends StatelessWidget {
  const _GuideStep({
    required this.number,
    required this.title,
    required this.body,
    required this.actionLabel,
    required this.onOpen,
    this.child,
  });

  final int number;
  final String title;
  final String body;
  final String actionLabel;
  final VoidCallback onOpen;
  final Widget? child;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          CircleAvatar(child: Text('$number')),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(title, style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 6),
                Text(body),
                if (child != null) ...<Widget>[
                  const SizedBox(height: 8),
                  child!,
                ],
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    onPressed: onOpen,
                    icon: const Icon(Icons.open_in_new, size: 16),
                    label: Text(actionLabel),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

/// Personal-use setup that avoids the Android OAuth client and SHA-1. The user
/// generates a refresh token once and the app exchanges it for access tokens.
class _TokenSetupPage extends StatefulWidget {
  const _TokenSetupPage({this.initial});

  final TokenConfig? initial;

  @override
  State<_TokenSetupPage> createState() => _TokenSetupPageState();
}

class _TokenSetupPageState extends State<_TokenSetupPage> {
  late final TextEditingController _clientIdController;
  late final TextEditingController _secretController;
  late final TextEditingController _refreshController;
  late final TokenAuthService _tokenAuth;
  bool _busy = false;
  bool _obscureSecret = true;
  bool _obscureRefresh = true;

  @override
  void initState() {
    super.initState();
    _clientIdController = TextEditingController(
      text: widget.initial?.clientId ?? '',
    );
    _secretController = TextEditingController(
      text: widget.initial?.clientSecret ?? '',
    );
    _refreshController = TextEditingController(
      text: widget.initial?.refreshToken ?? '',
    );
    _tokenAuth = TokenAuthService();
  }

  @override
  void dispose() {
    _clientIdController.dispose();
    _secretController.dispose();
    _refreshController.dispose();
    super.dispose();
  }

  Future<void> _openPlayground() async {
    try {
      await launchUrl(
        Uri.parse(AppConfig.oauthPlaygroundUrl),
        mode: LaunchMode.externalApplication,
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open the browser: $error')),
      );
    }
  }

  Future<void> _save() async {
    final TokenConfig config = TokenConfig(
      clientId: _clientIdController.text,
      clientSecret: _secretController.text,
      refreshToken: _refreshController.text,
    );
    if (!config.isValid) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Fill in client ID, client secret and refresh token.'),
        ),
      );
      return;
    }
    setState(() => _busy = true);
    try {
      await _tokenAuth.session(config);
      if (!mounted) return;
      Navigator.of(context).pop(config);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not verify the token: $error')),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _field({
    required TextEditingController controller,
    required String label,
    required String hint,
    bool obscure = false,
    bool? obscureToggle,
    VoidCallback? onToggle,
  }) => TextField(
    controller: controller,
    obscureText: obscure,
    keyboardType: TextInputType.url,
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
      border: const OutlineInputBorder(),
      suffixIcon: onToggle == null
          ? null
          : IconButton(
              tooltip: obscureToggle == true ? 'Show' : 'Hide',
              onPressed: onToggle,
              icon: Icon(
                obscureToggle == true ? Icons.visibility : Icons.visibility_off,
              ),
            ),
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Refresh token setup'),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
      ],
    ),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const Text(
                  'Simpler personal-use option',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 6),
                const Text(
                  'No Android OAuth client or SHA-1 is needed. Generate one '
                  'refresh token and paste it below. The app will renew access '
                  'tokens automatically. Credentials stay only on this device.',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: _openPlayground,
                  icon: const Icon(Icons.open_in_new),
                  label: const Text('Open Google OAuth Playground'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        const Text(
          'How to generate the token',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        const SelectableText(
          '1. Tap "Open Google OAuth Playground" above.\n'
          '2. Tap the gear icon, turn on "Use your own OAuth credentials", and enter your Web app client ID and secret.\n'
          '3. In Step 1, paste this scope and authorize:\n'
          '   https://www.googleapis.com/auth/drive\n'
          '4. In Step 2, tap "Exchange authorization code for tokens".\n'
          '5. Copy the Refresh token and paste it below.\n\n'
          'Tip: ignore the access token — it expires quickly. The refresh token is the one you need.',
          style: TextStyle(height: 1.4),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: () async {
            await Clipboard.setData(
              const ClipboardData(text: AppConfig.driveScope),
            );
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Drive scope copied')),
            );
          },
          icon: const Icon(Icons.copy),
          label: const Text('Copy Drive scope'),
        ),
        const SizedBox(height: 20),
        _field(
          controller: _clientIdController,
          label: 'Web application client ID',
          hint: 'xxxxxxx.apps.googleusercontent.com',
        ),
        const SizedBox(height: 12),
        _field(
          controller: _secretController,
          label: 'Client secret',
          hint: 'from the same Web OAuth client',
          obscure: _obscureSecret,
          obscureToggle: _obscureSecret,
          onToggle: () => setState(() => _obscureSecret = !_obscureSecret),
        ),
        const SizedBox(height: 12),
        _field(
          controller: _refreshController,
          label: 'Refresh token',
          hint: 'from OAuth Playground Step 2',
          obscure: _obscureRefresh,
          obscureToggle: _obscureRefresh,
          onToggle: () => setState(() => _obscureRefresh = !_obscureRefresh),
        ),
        const SizedBox(height: 20),
        FilledButton.icon(
          onPressed: _busy ? null : _save,
          icon: _busy
              ? const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.check),
          label: Text(_busy ? 'Verifying…' : 'Save and verify token'),
        ),
        const SizedBox(height: 16),
        const Text(
          'Security: anyone with these values can access your Drive files. '
          'Use this mode only on a device you trust.',
          style: TextStyle(fontSize: 12, color: Colors.orange),
        ),
      ],
    ),
  );
}
