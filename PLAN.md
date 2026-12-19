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

## Progress (checkpoint 18 Dec 2026)

Tested on an Android 16 emulator on the PC, unless marked otherwise.

- **Phase 0, done:** GitHub repo, signing key and secrets, build workflow. Flutter 3.50.3, JDK 17, the Android SDK and an emulator are installed in `C:\dev` for local testing.
- **Phase 1, done:** Dart download engine.
  - Multi-connection downloads, resume, retries, speed limit and YouTube-style 10 MB requests all work.
  - Measured on the PC: 6.6 MB/s on 1 connection and 16.2 MB/s on 8.
  - Two bugs found by testing and fixed: a fake "Chrome" User-Agent made servers throttle or hang up, and file writes and flushes could collide.
- **Phase 2, done:** the app.
  - Glass home screen, list, filters, add sheet, details sheet with segment map, settings.
  - Share-to-MDM, a background service with a progress notification, and notifications.
  - Files saved to Download/MDM; the 10 MB and 100 MB test files are byte-for-byte correct.
  - Auto-resume after the app is killed.
- **Phase 3, done on Android:** yt-dlp through youtubedl-android 0.18.1, which bundles QuickJS for YouTube.
  - A YouTube link gives a quality menu, then video and sound download through MDM's engine and FFmpeg joins them into an MP4 with both tracks.
  - yt-dlp's cache is on, so YouTube's JavaScript challenge is solved once per player version.
- **Phase 4, done on Android:**
  - The in-app browser catches HLS streams while they play, and they open on their own page.
  - yt-dlp lists the stream's qualities, and the chosen one downloads: the hls.js demo stream came out as a correct 10 min 35 s MP4 with picture and sound.
  - The "dead taps" were the emulator's software graphics freezing on a playing web video ("MDM isn't responding"), not an MDM bug.
- **Phase 5 (iPhone), started 18 Dec:**
  - GitHub builds the iPhone app successfully.
  - YouTube on iPhone uses youtube_explode_dart, tested on a real video with MDM's engine downloading the streams. It's also Android's backup when yt-dlp fails on YouTube.
  - Picture and sound are joined with AVFoundation (Swift), not FFmpeg.
  - The iPhone quality menu only offers MP4/H.264/HEVC video and AAC sound, and no MP3.
- **Android fixes after testing on your phone, 18 Dec** (all tested on a fresh install of the release build, the same kind you install):
  - The "sg" error: Android's code shrinker (R8) broke yt-dlp's setup in release builds. Shrinking is now off (the APK is a little bigger).
  - On a fresh install, yt-dlp's first update could rewrite its program while a search read it ("bad local file header"). Searches, downloads and updates now take turns.
  - YouTube shared from another app: quality menu in ~36 s on first use, MP4 with picture and sound.
  - Free streaming sites: MDM now downloads caught HLS streams itself (port of CDM's HLS code and repair.rs). Tested on a local test site that copies their tricks: the player inside another site's iframe, a playlist disguised as .txt, a Referer lock, every piece dressed as a PNG and XOR-scrambled. Result: a correct 10 min 34 s MP4 with picture and sound; AES-128 streams are covered by a test. Killing the app halfway resumes where it stopped.
  - Browser pop-up ads: pop-ups to other sites are dropped; same-site ones (next episode) open in place.
  - The emulator crashes when a web page plays video (emulated graphics); real phones don't, so the test page loads the stream without playing it.
- **More Android fixes, 18 Dec evening** (tested the same way):
  - Sites that need a login (Vimeo, Reddit, often Instagram): MDM sees yt-dlp's "log in" answer and retries with your login from MDM's browser. If you aren't logged in there, it says so and offers a Log in button. Tested with a local members-only site end to end. YouTube never gets your login.
  - Dailymotion: a 46-minute video downloaded complete. yt-dlp now waits longer between retries when a server says "busy", and MDM resumes yt-dlp up to 3 times. yt-dlp's temporary pieces stay in MDM's own folder; only the finished file goes to Download/MDM.
  - Streams with separate sound (Apple's sample stream, byte-range pieces): correct 10-minute MP4. MDM prefers versions with AAC sound and H.264 video, which play everywhere; size estimates use the average bitrate.
  - Instagram reels come out as normal MP4s, so galleries show the right length.
  - The browser's caught list shows a stream once, as "All qualities", and pasted stream links are named after their folder, not "master".
  - Checked but not fixable in MDM: TikTok is blocked in India, and some of yt-dlp's own test links for X and Facebook are dead.
- **Full check of the phone build, 19 Dec** (GitHub build 5, ARM, on the emulator's ARM translator; yt-dlp/FFmpeg can't run there, so those parts were re-checked on the x86 build):
  - Passed: first launch and notification permission; a 150 MB file over several connections (byte-exact); pause/resume; downloading with the app in the background; killed mid-download and continued; cleared from recent apps mid-download and finished; delete (finished and running); checksum, share, open; speed limit; a PDF link inside shared text (named from the server, filed under Documents); browser catching with pop-ups blocked; the stream downloader with un-scrambling; YouTube M4A and MP3.
  - Fixed: after Back, reopening could show a black screen on the ARM emulator, so Back now hides MDM instead of closing it. A stream FFmpeg can't convert is kept as .ts instead of being lost. Open falls back to "any video" when no app claims the exact type. MDM now has its own app icon (it was Flutter's logo).
  - Still only checkable on a real phone: real sites with a real account, and phone-specific behaviour (battery savers on some brands).
- **Speed check, 19 Dec** (you found streams and YouTube slow on your phone):
  - Streams caught in the browser: MDM decrypted them in Dart at about 6 MB/s on the PC (2 to 3 on a phone), on the screen's thread, and waited for each slow piece before asking for more. Now Android's own AES does the decryption (the processor's AES instructions), a faster Dart version is the backup, 8 pieces are fetched at a time (the connections setting), and a slow piece no longer holds up the others (up to 64 MB of pieces wait in memory). On a test stream like a slow site: 2.6 MB/s before, 6.7 MB/s after, byte-identical; stop and resume still exact.
  - YouTube: the phone's yt-dlp solves YouTube's speed challenge (no throttled links) and MDM downloads with 8 connections in 10 MB requests, which is right. The slow part is the lookup before the quality menu (yt-dlp's JavaScript engine on the phone). YouTube also limits speed per internet address: after a day of tests, this PC got about 2 MB/s in total however many connections.
  - Fixed: a link shared while MDM was closed could stay on "Checking the link…" forever (the add sheet started before MDM had loaded).
  - Found: youtube_explode_dart 3.1.0 (the newest) can't read YouTube's streams right now with any client. Android doesn't need it (yt-dlp works), but the iPhone relies on it: check again before the iPhone phase.
- **Changes from the original plan:**
  - State uses Flutter's own ChangeNotifier, not Riverpod.
  - Data is stored as one JSON file, not Drift.
  - Plain Navigator, not go_router.
  - On Android, yt-dlp downloads HLS/DASH and FFmpeg comes from youtubedl-android (no ffmpeg_kit).
  - The android/ and ios/ folders are in the repo.

## Next (Phase 5, iPhone, then the final push)
1. Done: push, GitHub build (Android signed APK + iPhone IPA), iPhone YouTube, AVFoundation joining.
2. Install the IPA with AltStore and test on the real iPhone.
3. Later: yt-dlp with Python inside the iPhone app (more sites).
4. iPhone HLS from the browser: the Dart HLS downloader exists now (Android uses it); iPhone still needs TS→MP4 without FFmpeg.
5. Background downloads on iPhone: hand unfinished pieces to URLSession.
6. iPhone share menu (Share Extension; its Xcode target is added during the cloud build).
7. Install on your phones: the APK from GitHub Releases, and the IPA through AltStore (walkthrough).
8. Small items:
   - done: browser catches now use the page's title; YouTube thumbnails use hqdefault.jpg
   - set-up note: the PC's IPv6 route to GitHub's download server is broken, so local Java builds use `-Djava.net.preferIPv4Stack=true`

## Risks
- yt-dlp on iPhone is the biggest unknown, so phase 5 starts with a test version and the fallback is youtube_explode_dart (broken by YouTube on 19 Dec; check for an update first).
- YouTube changes often. yt-dlp updates itself, and failed downloads ask yt-dlp for fresh addresses.
- Heavy blur can make scrolling stutter on older phones, so we test the glass effects early on your real devices.
