# Plan: MDM (Mobile Download Manager): Flutter, Android + iPhone

## Your decisions
- Name: MDM. Personal use only. Android installs from an APK; the iPhone gets it through AltStore with your free Apple ID, refreshed automatically every 7 days.
- Flow: paste or share a link, yt-dlp finds the video, a quality menu appears, and the download starts.
- Sites yt-dlp doesn't know open in MDM's in-app browser. You press play, and MDM catches the stream like your CDM extension does.
- Engine: rewritten in Dart, using your CDM Rust code as the reference for how everything should work.
- Version 1 (v1) is core only: multi-connection downloads, resume, retries, speed limit, HLS/DASH, quality menu, categories, checksums and notifications. Queues, batch downloads, FTP and backup come later.
- Saved to Download/MDM on Android and to the Files app on iPhone (with a "Save to Photos" button).
- Look: a glass-style design, smooth and interactive.
- Code: a public GitHub repo for now, so GitHub Actions builds both the Android and iPhone apps for free with no minute limit. When it goes private later, iPhone builds move to Codemagic. No passwords or keys ever go in the repo.
- Testing: your real Android phone over USB, and your iPhone through AltStore.
- DRM-protected streams (Widevine, FairPlay, PlayReady) are skipped with a message, the same rule CDM already follows.

## Architecture
- Flutter, with Riverpod for state, go_router for screens, and Drift (SQLite) to store downloads and their progress.
- Engine (Dart, running in the background so the screens stay smooth), ported from CDM's engine crate:
  - splits each download into pieces on the fly and moves work away from slow connections
  - writes each piece straight into one pre-sized file, so nothing has to be joined at the end
  - saves which pieces are done, and checks the file hasn't changed before resuming (If-Range)
  - asks YouTube's servers for at most 10 MiB at a time, so they don't slow the download down
  - speed limit and a per-server connection limit
- Streams, ported from CDM's media crate: HLS/DASH parsing, AES-128 decryption, checks that every downloaded piece is real video, and live recording. FFmpeg (the ffmpeg_kit_flutter_new fork) joins video and audio.
- Android: a foreground service with a progress notification keeps downloads running. yt-dlp runs through youtubedl-android with a bundled JavaScript engine, and updates itself.
- iPhone: Python runs inside the app to run yt-dlp, using Apple's built-in JavaScriptCore for YouTube. If that fails, MDM uses youtube_explode_dart instead.
- iPhone background: when you leave the app, unfinished pieces move to Apple's background downloader (URLSession), and full speed resumes when you return.
- In-app browser (flutter_inappwebview), with a port of your extension's sniffer.js/lib.js, a floating Download button and a quality menu.
- Glass UI: blurred see-through bars, sheets and cards, animated progress and haptics. Blur is kept off long scrolling lists so scrolling stays at 60 to 120 fps.

## Phases
0. Nothing to install on the PC: GitHub builds everything. Every push runs a quick check (`flutter analyze`, the code checker, plus the tests), then the APK and iPhone builds. CI runs `flutter create` to make the standard Android/iOS files, and MDM's own native code lives in small local plugins, so nobody edits Xcode files by hand. The signing key is made with Git's OpenSSL. AltStore is still set up for the iPhone.
1. Dart download engine, with tests that run against your existing cdm-testserver.
2. App shell and glass UI: download list, add link, share-to-app, clipboard detection, quality menu, notifications, saving to Download/MDM.
3. Android: yt-dlp, HLS/DASH downloads, FFmpeg joining.
4. In-app browser that catches video streams.
5. iPhone: first a test version (Python + yt-dlp + JavaScriptCore), then the URLSession hand-off, a Codemagic build, and installing with AltStore.
6. Polish, then the later features when you ask for them.

## Risks
- yt-dlp on iPhone is the biggest unknown, so phase 5 starts with a test version and the fallback is youtube_explode_dart.
- YouTube changes often. yt-dlp updates itself, and failed downloads ask yt-dlp for fresh addresses.
- Heavy blur can make scrolling stutter on older phones, so we test the glass effects early on your real devices.
