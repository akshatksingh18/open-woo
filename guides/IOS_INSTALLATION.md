# Build the app

Two ways to get an app you can install: an unsigned IPA from GitHub Actions (no Mac needed), or
Xcode on a Mac. Then follow [Sign, install and keep your data](IOS_SIDELOAD.md).

## Option A: unsigned IPA from GitHub Actions

1. Fork the repository, keep it public and enable Actions on the **Actions** tab.
   `personal-ios.yml` skips private repositories because macOS minutes cost money there; remove the
   `if:` line in that file to build privately.
2. Run **personal iPhone sideload** from the Actions tab, or `gh workflow run personal-ios.yml`.
3. When it is green, download the `open-woo-personal-iphone` artifact (kept 14 days). It holds the
   unsigned `.ipa`, a manifest with the version and source commit, and a SHA-256 file.

No Apple credentials are used or needed. The workflow runs `flutter build ios --release
--no-codesign`, then `tool/personal_ios.py validate` checks the payload.

## Option B: Xcode on a Mac

1. Install Xcode, CocoaPods and the Flutter version pinned in `.github/workflows/test.yml`.
2. Copy `ios/Config/Signing.xcconfig.example` to `ios/Config/Signing.xcconfig` and set your own
   values. The file is ignored by Git.

   ```
   APP_BUNDLE_IDENTIFIER = com.yourname.openwoo
   APPLE_DEVELOPMENT_TEAM = YOURTEAMID
   ```

3. Run `flutter pub get`, then `flutter run --release` with the phone connected, or open
   `ios/Runner.xcworkspace` and run the `Runner` scheme. Use release mode for daily use: a debug
   build does not start from the home screen without a debugger.

## Your own bundle ID

| You are | Change |
|---|---|
| signing the IPA with Sideloadly | nothing; it gives the app an ID under your account |
| signing in Xcode | `ios/Config/Signing.xcconfig`, as above |
| changing the default for your fork | `APP_BUNDLE_IDENTIFIER` in `ios/Config/Signing.defaults.xcconfig` **and** `BUNDLE_ID` in `tool/personal_ios.py`, which checks the built IPA |

Choose the ID once. iOS ties the app's data, pairing and keychain to it, so a different ID is a
different app with an empty database.

## What the app contains

`tool/personal_ios.py` and its tests enforce this, so changing it means changing them too:

- One target, `Runner`, with no extension, widget, Watch app or Live Activity, and an empty
  entitlements file. A free Apple account cannot provision more.
- No HealthKit, App Groups, Firebase, telemetry or bundled secrets.
- Background modes: `bluetooth-central`, `location`, `audio`, `fetch`, `processing`.
- Location asks for While Using; only the optional Pushups home reminder asks for Always.
- AccessorySetupKit entries for the band, generated from the band registry.

Every build you keep needs a new `version:` build number in `pubspec.yaml`;
`tool/personal_ios_accepted_builds.json` lists numbers that must not be reused.

## Check it before relying on it

A green build proves it compiles and that the payload is right, nothing about the radio. On your own
phone and band, check: pairing, denying and re-allowing Bluetooth, going out of range and back with
the phone locked, an overnight sync, restart of phone and band, a GPS run with the screen locked,
notifications, and an encrypted backup restored successfully.
