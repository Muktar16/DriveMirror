import 'package:googleapis/drive/v3.dart' as drive;
import 'package:googleapis_auth/auth_io.dart' as auth;

import 'config.dart';
import 'google_drive.dart';

/// Personal-use alternative to Google Sign-In.
///
/// A refresh token is pasted into the app once. The auth client then exchanges
/// it for short-lived access tokens automatically, so the user never has to
/// paste an expiring access token again.
class TokenConfig {
  const TokenConfig({
    required this.clientId,
    required this.clientSecret,
    required this.refreshToken,
  });

  final String clientId;
  final String clientSecret;
  final String refreshToken;

  bool get isValid =>
      clientId.trim().isNotEmpty &&
      clientSecret.trim().isNotEmpty &&
      refreshToken.trim().isNotEmpty;
}

class TokenAuthService {
  /// Builds an authenticated Drive client and verifies the token works by
  /// reading the signed-in account from Drive's `about` endpoint.
  Future<DriveSession> session(TokenConfig config) async {
    if (!config.isValid) {
      throw StateError(
        'Client ID, client secret and refresh token are all required.',
      );
    }
    final auth.ClientId clientId = auth.ClientId(
      config.clientId.trim(),
      config.clientSecret.trim(),
    );
    final auth.AutoRefreshingAuthClient client = await auth
        .clientViaRefreshToken(clientId, config.refreshToken.trim(), <String>[
          AppConfig.driveScope,
        ]);
    final drive.DriveApi api = drive.DriveApi(client);
    final drive.About about = await api.about.get(
      $fields: 'user(emailAddress)',
    );
    final String email =
        about.user?.emailAddress ?? 'token-account@local.invalid';
    return DriveSession(api: api, email: email);
  }
}
