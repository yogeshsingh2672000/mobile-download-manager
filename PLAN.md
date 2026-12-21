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

## iPhone phase (started 19 Dec; status 21 Dec)

Your choices: AltStore with your main Apple ID; iPhone on iOS 27.3; background downloads through Apple's background downloader (URLSession); the iPhone test lab is allowed.

- **Test lab** (`.github/workflows/ios-lab.yml`, `tool/lab/`): Claude starts it with `bash tool/lab/start.sh <task>`. It applies the uncommitted changes to the pushed commit and runs on GitHub's Mac with the iPhone simulator. Tasks:
  - `smoke`: build, start, screenshot. Passed: MDM starts on the simulator.
  - `remux`: downloads real test streams with MDM's downloader, converts them, then checks them with Apple's AVFoundation, FFmpeg, and a byte-for-byte comparison with the stream (`tool/lab/mp4check.py out.mp4 video.ts`).
  - `parts`: in-app checks of Python/yt-dlp, the YouTube puzzle solver, AES and the converter.
- **YouTube and other sites on iPhone: working in the app.**
  - yt-dlp runs inside MDM through embedded Python (serious_python_darwin 6.1.4, Python 3.14). The code is in `python/main.py`: a small server on 127.0.0.1 with a secret token, which restarts itself if iOS takes its socket away.
  - YouTube's puzzle is solved with Apple's JavaScriptCore (`python/mdm_jsc.py`).
  - The Dart side is `lib/src/platform/ios_ytdlp.dart`. `tool/ci/pack_python.sh` packs Python for the build (build.yml and the lab).
  - 20 Dec, fixed: the app sent its requests to Python in pieces ("chunked"), which Python's server can't read. Now stream lookups work in the app.
  - YouTube lookups can't be tested in the lab: YouTube asks GitHub's computers to sign in ("not a bot"). From a home connection they work: 7.7 s on the PC, with Node standing in for JavaScriptCore. The `/solve` self-check tests the puzzle solver itself in the lab, against answers worked out with Node.
  - Needs yt-dlp 2026.12.12 and yt-dlp-ejs 0.9.0, which need Python 3.11+ (pip on Python 3.10 silently fetches old versions).
- **Streams on iPhone: converter proven.**
  - `lib/src/media/ts_mp4.dart` turns MPEG-TS (and Apple's packed AAC sound) into MP4 without FFmpeg: H.264 with AAC or MP3. HEVC and AC-3 in TS are refused, and the stream is kept as .ts.
  - 20 Dec, fixed: picture data that one packet split across two was lost (the "Cannot Decode" on Main/High profile).
  - Now all four test streams decode completely on Apple's stack with zero FFmpeg errors: Baseline; Main profile (30 min, 331 MB, converted in 2 s); High profile with separate sound; and fragmented MP4. Every converted file matches its stream byte for byte.
- **Also done:** the iPhone's own AES (CommonCrypto); MP4 re-saving; the iPhone quality menu offers HLS (MDM's downloader) and DASH (yt-dlp); Python starts in the background when MDM opens.
- **Android checked with these changes (20 Dec):** the release APK builds (the Python plugin's path_provider brings a small JNI library; Gradle installs CMake 3.22.1 for it), MDM starts on the emulator, and all unit tests pass.

- **Committed 20 Dec as e338d2e** (in-app yt-dlp, converter, lab checks). Build 9 was published from it.
  - Bug found after it: build 9 closes itself seconds after its first start. Python was started twice: the warm-up and the weekly update asked at the same moment, and a second Python start ends the app.
  - Fixed (not committed yet): Python starts once per app (`platform_bridge.dart` `_ios()`, `IosYtdlp._starting`). The lab smoke run now shows MDM's home screen 20 s after launch.
- **Background downloads (written, being tested in the lab):**
  - When MDM becomes inactive (iOS delays pieces started later), the unfinished pieces go to iOS's background downloader.
    - Plain files: byte ranges of 8 MB or less, written straight into the partial file.
    - HLS: one piece per segment, saved as files that the HLS downloader then uses instead of fetching.
  - When MDM is hidden, its own connections stop.
  - On return, or when iOS reports every piece finished, MDM takes the finished ones back and carries on.
  - The pieces' description is kept by the Swift side, so this works even after iOS closed MDM.
  - Code: `lib/src/data/handoff.dart`, the manager's "iPhone: background downloads" section, `MediaRunner.handoffPieces`, and `MdmHandoff` in AppDelegate.swift.
  - Lab task `background` (`integration_test/iphone_background_test.dart`): a 158 MB file and an HLS stream with separate sound, through a simulated leave and return.
- **Share to MDM (written, builds):** `ios/ShareExtension` (a target in project.pbxproj) opens `mdm://add?url=…`; SceneDelegate passes it to Dart, which opens the add sheet. If iOS won't open MDM from the extension, the link is copied and MDM offers to paste it.
  - The lab can't tap iOS's "Open in MDM?" prompt, so the native hand-over of the link needs one check on the real iPhone.
- **Tap-through test** (`ui` task, `integration_test/iphone_ui_test.dart`): paste a stream link → pick 184p → MP4; paste a plain file → Start download → same size as the server's.
- Lab note: Flutter's app/scene delegates get UIKit's methods mirrored into Swift, so hooks there need `override` (checked by the compiler in the lab).

- **Lab fixes on 20 Dec evening:**
  - Google's sample video server now refuses downloads (403). The background test uses test-videos.co.uk (30 MB, with ranges) and the stream at 540p.
  - The add sheet no longer waits for the answer to iOS's notification prompt. The lab never answers it, so the tap-through test sat on "Starting…".
  - The tap-through test now scrolls to the quality before tapping it.

- **21 Dec: all lab checks pass.**
  - `background`: leaving MDM mid-download, iOS fetched the rest. The 30 MB file matches the server byte for byte; the 540p stream with separate sound became a 162 MB MP4, 15 s after leaving.
  - `ui`: paste a stream link → 184p → 19.8 MB MP4 in 4 s; paste a plain file → Start download → the server's exact size.
  - Also fixed: a site that refuses (HTTP 403/404/5xx) is now named as such, not shown as "Check the internet connection" (`friendlyMediaError`, `test/errors_test.dart`).

### Next
1. Commit, then install the new IPA with AltStore (main Apple ID, Developer Mode on). On the iPhone, check: a YouTube download; Share → MDM; leave MDM during a download and come back.
2. Small items: delete the two fake test files in the Android test emulator's Download/MDM.

## Risks
- yt-dlp on iPhone runs inside MDM with JavaScriptCore for YouTube; a YouTube download on the real iPhone is still to be seen. youtube_explode_dart (broken by YouTube on 19 Dec) stays as the last backup.
- YouTube changes often. yt-dlp updates itself, and failed downloads ask yt-dlp for fresh addresses.
- Heavy blur can make scrolling stutter on older phones, so we test the glass effects early on your real devices.
