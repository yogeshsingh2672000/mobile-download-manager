# MDM: Mobile Download Manager

A personal IDM-style download manager for Android and iPhone, built with Flutter. See [PLAN.md](PLAN.md) for the plan and the decisions behind it.

## Get the app

Every build is published on the [latest release](../../releases/latest).

- **Android:** open the release page on your phone, download `mdm.apk` and open it. New versions install over the old one.
- **iPhone:** install `mdm.ipa` with AltStore: use the AltServer tray icon on Windows → **Sideload .ipa**, or open the file in AltStore on the iPhone.

## How it is built

Nothing needs to be installed on the PC. Every push to `main` runs [`.github/workflows/build.yml`](.github/workflows/build.yml):

1. **Analyze and test:** `flutter analyze` and `flutter test`.
2. **Android APK:** builds for arm64 and signs it with the MDM key from the repo secrets ([`tool/ci/sign_apk.sh`](tool/ci/sign_apk.sh)).
3. **iPhone app:** builds an unsigned `.ipa`. AltStore signs it with your Apple ID when you install it.
4. **Publish:** puts both files on a new GitHub release.

The `android/` and `ios/` folders are not in the repo: the build generates them with `flutter create` ([`tool/ci/prepare_platforms.sh`](tool/ci/prepare_platforms.sh)). MDM's own native code will live in plugin packages under `packages/`.

## Signing key

The Android key never goes in the repo. The build reads it from these repository secrets: `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD` and `ANDROID_KEY_ALIAS`. Keep a backup of the key file and its password: without them, a new APK can't install over the old app.
