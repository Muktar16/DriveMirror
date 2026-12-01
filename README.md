# DriveMirror
Mirror any Android folder with Google Drive — automatically, in both directions.
# Drive Sync

A complete Flutter Android app that keeps a folder on your Android device mirrored
with a dedicated `Drive Sync` folder in Google Drive.

The Flutter project is the only app in this repository and lives in
[`drive_sync/`](drive_sync/).

## What the app does

- Pick any Android folder using the system folder picker (Storage Access
  Framework) and keep persistent read/write access to it.
- Sign in with Google and authorize the full `drive` scope so files added from
  the Drive website or another device are visible.
- Recursively mirror files and folders in both directions:
  - new local files are uploaded;
  - new Drive files are downloaded;
  - newer modification time wins when both sides have a file;
  - deletions are propagated using the last successful sync as a baseline;
  - optional "keep both copies" conflict policy;
  - type conflicts (file vs folder) are preserved under conflict names.
- Show live progress, status and an activity log.
- Include an in-app guided Google Cloud setup with direct console links and
  copyable package name/SHA-1; no credentials are hardcoded.
- Support a simpler personal-use mode where a refresh token, client ID and
  client secret are entered in the app instead of creating an Android OAuth
  client.
- Run periodic background sync with WorkManager (network required, 15-minute
  minimum interval) using a foreground-service notification for long runs.
- Refresh Drive authorization before every sync so expired access tokens do
  not break background work.

See [`drive_sync/README.md`](drive_sync/README.md) for setup and build
instructions.
