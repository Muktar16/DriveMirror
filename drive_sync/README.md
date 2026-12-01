# DriveMirror (Flutter)

Mirror any Android folder with Google Drive — automatically, in both directions.

DriveMirror keeps a folder on your Android device in sync with a dedicated
`Drive Sync` folder in Google Drive. Choose any local folder, connect your
Google account, and DriveMirror copies files and folders both ways — uploads
from your phone, downloads from Drive, edits, deletions, and new folders.
Newer changes win when both sides are edited, with optional keep-both conflict
handling. Background sync keeps files updated automatically, and credentials
stay only on your device.

## 1. Google Cloud setup

You need a Google Cloud project. The app uses Google Sign-In (Credential
Manager on Android) plus the Drive REST API.

1. Open [Google Cloud Console](https://console.cloud.google.com/) and create or
   select a project.
2. Enable **Google Drive API** (APIs & Services → Library).
3. Configure the **OAuth consent screen**:
   - User type: External (or Internal for Workspace).
   - Add the Google account you will test with as a **Test user**.
4. Create two OAuth clients under APIs & Services → Credentials:
   - **Android** client:
     - Package name: `com.example.drivesync`
     - SHA-1: your debug signing certificate fingerprint (see below).
   - **Web application** client:
     - Copy its **Client ID** (ends in `.apps.googleusercontent.com`).
       This is the value you paste into the app's Settings screen.

### Debug SHA-1

The Flutter debug build uses `~/.android/debug.keystore`:

```bash
keytool -list -v \
  -keystore ~/.android/debug.keystore \
  -alias androiddebugkey \
  -storepass android -keypass android | grep -i SHA1
```

If you change the application id or signing key, recreate the Android OAuth
client and reinstall the app.

## 2. Install and run

Toolchain used here: Flutter 3.50.1 (arm64), Dart 3.14.0, JDK 17, Android
compile SDK 37 / target SDK 35.

```bash
cd drive_sync
flutter pub get
flutter run
```

You can also provide the web client ID at build time instead of typing it in
the app:

```bash
flutter run --dart-define=GOOGLE_SERVER_CLIENT_ID=xxxx.apps.googleusercontent.com
```

To install a debug APK directly on a connected device:

```bash
flutter build apk --debug
adb install -r build/app/outputs/flutter-apk/app-debug.apk
```

If `adb devices` shows `unauthorized`, unlock the phone and accept the
**Allow USB debugging?** prompt (tick "Always allow from this computer").

## 3. Using the app

The app includes a guided setup. Tap **Connect Google Drive** without a client
ID, or open **Settings → Open setup guide**. It explains each Google Cloud step
and opens the relevant console pages for you. Package name and SHA-1 can be
copied from the guide.

1. Open **Settings** and paste the **Web application** OAuth client ID. Save.
2. Tap **Choose local folder** and select the folder you want to sync. Allow
   persistent access when Android asks.
3. Tap **Connect Google Drive** and grant the requested Drive permission.
4. Tap **Sync now**. Use the **Activity** tab to see per-file progress.

### Simpler personal-use option: refresh token

If you do not want to create an Android OAuth client, open **Settings → Use a
refresh token instead**. The app opens the Google OAuth Playground and explains
how to generate a refresh token using your Web OAuth client ID and secret. Paste
the client ID, client secret and refresh token into the app; it verifies the
token and renews access tokens automatically. No Android OAuth client or SHA-1
is needed in this mode. Only use it on a device you trust because anyone with
those values can access your Drive.

Automatic background sync is off by default. Turn it on in Settings and choose
an interval (15 minutes minimum). Android may delay or batch background work
depending on battery optimisation, so it is not a guaranteed real-time mirror.
Keep the app exempt from battery optimisation if you need more reliable
background syncing.

## Sync rules

- Each account gets its own `Drive Sync` folder at the root of My Drive.
- Paths and folder structure are preserved recursively.
- Local folder → Drive and Drive → local are both supported.
- If both copies exist, the one with the newer modification time wins. A 1.5 s
  tolerance avoids loops caused by timestamp precision differences.
- Deletions are propagated only when a path was present in the last successful
  sync and is now missing on exactly one side. A file that is edited after a
  deletion on the other side is restored instead of deleted.
- With **Keep both copies**, a simultaneous edit on both sides creates
  timestamped conflict copies on both sides before the newer copy is applied.
- Native Google Workspace documents (Docs, Sheets, Slides, Drawings) are
  skipped. They have no plain byte content and cannot be mirrored two-way
  without creating duplicate exported copies. Ordinary uploaded files (PDF,
  Office documents, images, etc.) sync normally.

## Permissions and privacy

- `INTERNET`: Drive API calls.
- `POST_NOTIFICATIONS`: foreground-service notification for background sync.
- `FOREGROUND_SERVICE` / `FOREGROUND_SERVICE_DATA_SYNC`: long background syncs.
- No broad storage permission is used; local access comes only from the folder
  you pick via SAF.
- The app requests the full `drive` scope so that files added to the
  `Drive Sync` folder from the Drive website or another device are visible.
  The sync engine only lists and modifies files inside its own root folder.
  Because this is a sensitive scope, add your account as a test user on the
  OAuth consent screen.

## Troubleshooting

- **"serverClientId must be provided on Android"**: the Web OAuth client ID is
  missing or the app was not restarted after saving it.
- **"Sign-in cancelled" after choosing an account**: the Android OAuth client
  usually has the wrong SHA-1 or package name.
- **"Folder permission expired"**: Android revoked SAF access; choose the
  folder again.
- **Background sync never runs**: check battery optimisation, notification
  permission, and that the device has network. OEM ROMs (Xiaomi, Samsung,
  OnePlus, etc.) often need extra auto-start settings.
