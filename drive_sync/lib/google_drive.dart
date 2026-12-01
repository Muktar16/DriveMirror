import 'package:extension_google_sign_in_as_googleapis_auth/extension_google_sign_in_as_googleapis_auth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:googleapis/drive/v3.dart' as drive;

import 'config.dart';

/// Wraps Google Sign-In 7.x and gives the sync engine an authenticated
/// Drive API client. The authorization is fetched fresh for every sync so an
/// expired one-hour access token never gets reused.
class GoogleAuthService {
  GoogleAuthService({GoogleSignIn? signIn})
    : _signIn = signIn ?? GoogleSignIn.instance;

  final GoogleSignIn _signIn;
  bool _initialized = false;
  String? _initializedWithClientId;
  GoogleSignInAccount? _user;

  String get _scopesWhere => AppConfig.driveScope;

  Future<void> initialize(String serverClientId) async {
    if (serverClientId.trim().isEmpty) {
      throw StateError(
        'A Google web OAuth client ID is required. Add it in Settings or pass '
        '--dart-define=GOOGLE_SERVER_CLIENT_ID=... when building.',
      );
    }
    if (_initialized) {
      if (_initializedWithClientId != serverClientId) {
        throw StateError(
          'Google sign-in was already initialized with a different client ID. '
          'Restart the app to apply the new client ID.',
        );
      }
      return;
    }
    await _signIn.initialize(serverClientId: serverClientId.trim());
    _initialized = true;
    _initializedWithClientId = serverClientId.trim();
  }

  /// Returns a cached account without showing UI. Safe to call at startup and
  /// from the background isolate.
  Future<GoogleSignInAccount?> restoreUser({String? serverClientId}) async {
    if (!_initialized) {
      if (serverClientId == null) return null;
      await initialize(serverClientId);
    }
    try {
      final GoogleSignInAccount? account = await _signIn
          .attemptLightweightAuthentication();
      if (account != null) _user = account;
      return account;
    } catch (_) {
      return null;
    }
  }

  /// Interactive sign-in. Must be called from a user gesture on Android.
  Future<GoogleSignInAccount> signIn({String? serverClientId}) async {
    if (!_initialized) await initialize(serverClientId ?? '');
    final GoogleSignInAccount account = await _signIn.authenticate(
      scopeHint: <String>[_scopesWhere],
    );
    _user = account;
    return account;
  }

  /// Requests (or silently reuses) the Drive scope and builds an API client.
  Future<DriveSession> driveSession(
    GoogleSignInAccount account, {
    bool interactive = false,
  }) async {
    final GoogleSignInClientAuthorization? authorization = await _authorization(
      account,
      interactive: interactive,
    );
    if (authorization == null) {
      throw StateError('Google Drive permission was not granted.');
    }
    final client = authorization.authClient(scopes: <String>[_scopesWhere]);
    return DriveSession(
      api: drive.DriveApi(client),
      authorization: authorization,
      email: account.email,
    );
  }

  Future<GoogleSignInClientAuthorization?> _authorization(
    GoogleSignInAccount account, {
    required bool interactive,
  }) async {
    final GoogleSignInAuthorizationClient client = account.authorizationClient;
    if (!interactive) {
      try {
        return await client.authorizationForScopes(<String>[_scopesWhere]);
      } catch (_) {
        return null;
      }
    }
    return client.authorizeScopes(<String>[_scopesWhere]);
  }

  Future<void> disconnect() async {
    await _signIn.disconnect();
    _user = null;
  }

  GoogleSignInAccount? get currentUser => _user;

  String? get initializedClientId => _initializedWithClientId;
}

/// An authenticated Drive client plus the account it belongs to.
class DriveSession {
  final drive.DriveApi api;

  /// Only present for Google Sign-In sessions. Token sessions omit it.
  final Object? authorization;
  final String email;

  const DriveSession({
    required this.api,
    this.authorization,
    required this.email,
  });
}
