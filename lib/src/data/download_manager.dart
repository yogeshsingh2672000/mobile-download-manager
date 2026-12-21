import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener, AppLifecycleState, WidgetsBinding;

import '../browser/site.dart';
import '../browser/site_cookies.dart';
import '../engine/engine.dart';
import '../engine/names.dart';
import '../media/hls_choices.dart';
import '../media/media_info.dart';
import '../media/media_job.dart';
import '../media/media_runner.dart';
import '../media/quality.dart';
import '../media/youtube_fallback.dart';
import '../platform/platform_bridge.dart';
import '../util/format.dart';
import 'download_item.dart';
import 'handoff.dart';
import 'settings.dart';

/// The download list and everything that happens to it: queueing, starting,
/// pausing, resuming after a restart, saving, notifications.
class DownloadManager extends ChangeNotifier {
  DownloadManager({required this.platform, this.engineConfig});

  final PlatformBridge platform;
  final EngineConfig? engineConfig;
  late DownloadEngine _engine;
  late String _downloadDir;
  late File _store;

  final List<DownloadItem> items = [];
  Settings settings = Settings();
  bool ready = false;
  final Completer<void> _ready = Completer<void>();

  /// Completes once [init] is done. A link shared to MDM while it was closed
  /// opens the add sheet before that.
  Future<void> get whenReady => _ready.future;

  final Map<String, DownloadTask> _tasks = {};
  final Map<String, MediaRunner> _media = {};
  late String _partsDir;
  final Map<String, List<String>> _logs = {};
  Timer? _saveTimer;
  Timer? _serviceTimer;
  bool _serviceShown = false;
  int _nextNotificationId = 1000;

  /// Loads the saved list and settings, then continues unfinished downloads.
  Future<void> init() async {
    _downloadDir = await platform.downloadDir();
    _partsDir = await platform.partsDir();
    await Directory(_partsDir).create(recursive: true);
    final dataDir = await platform.appDataDir();
    await Directory(dataDir).create(recursive: true);
    _store = File(joinPath(dataDir, 'mdm.json'));
    await _load();
    final base = engineConfig ?? const EngineConfig();
    _engine = DownloadEngine(
      config: EngineConfig(
        userAgent: base.userAgent,
        connectTimeout: base.connectTimeout,
        readTimeout: base.readTimeout,
        maxRetries: base.maxRetries,
        retryDelay: base.retryDelay,
        minSegmentSize: base.minSegmentSize,
        checkpointInterval: base.checkpointInterval,
        perServerLimit: base.perServerLimit,
        globalSpeedLimit: settings.speedLimitBytes,
        freeSpace: base.freeSpace ?? platform.freeSpace,
      ),
    );
    for (final item in items) {
      // Running when the app stopped: continue it.
      if (item.status == DownloadStatus.running) {
        item.status = DownloadStatus.queued;
      }
    }
    ready = true;
    _ready.complete();
    notifyListeners();
    if (Platform.isIOS) {
      _watchLifecycle();
    }
    _pump();
    unawaited(platform.warmUpYtdlp());
    _updateYtdlpWeekly();
  }

  /// yt-dlp needs updates as websites change; check once a week.
  void _updateYtdlpWeekly() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - settings.lastYtdlpUpdate < const Duration(days: 7).inMilliseconds) {
      return;
    }
    unawaited(platform.ytdlpUpdate().then((status) {
      if (status != null) {
        settings.lastYtdlpUpdate = now;
        _saveSoon();
      }
    }));
  }

  /// Asks yt-dlp what videos a web page has. On failure it updates yt-dlp once
  /// (sites change often) and tries again.
  ///
  /// youtube_explode_dart is the backup when yt-dlp fails on YouTube.
  Future<MediaInfo> findMedia(String url, {Map<String, String> headers = const {}}) async {
    try {
      return MediaInfo.fromYtdlpJson(await platform.extract(url, headers: headers));
    } on MediaToolError catch (first) {
      if (first.message.contains('not available on this phone')) {
        rethrow;
      }
      // YouTube is left out: yt-dlp with an account's cookies can get it flagged.
      if (needsLogin(first.message) && !isYouTube(url)) {
        return _withLogin(url, headers);
      }
      // An update waits for running yt-dlp downloads; don't keep the user waiting long.
      final status = await platform.ytdlpUpdate().timeout(const Duration(seconds: 60), onTimeout: () => null);
      if (status == 'DONE') {
        settings.lastYtdlpUpdate = DateTime.now().millisecondsSinceEpoch;
        try {
          return MediaInfo.fromYtdlpJson(await platform.extract(url, headers: headers));
        } on MediaToolError catch (second) {
          if (!isYouTube(url)) {
            throw MediaToolError(friendlyMediaError(second.message));
          }
        }
      }
      if (isYouTube(url)) {
        return _youtube(url);
      }
      throw MediaToolError(friendlyMediaError(first.message));
    }
  }

  /// Asks yt-dlp again with the site's login from MDM's browser.
  Future<MediaInfo> _withLogin(String url, Map<String, String> headers) async {
    final site = siteOf(Uri.parse(url).host);
    final cookies = await siteCookies(url);
    if (cookies != null) {
      try {
        return MediaInfo.fromYtdlpJson(await platform.extract(url, headers: headers, cookies: cookies)).withLogin();
      } on MediaToolError catch (e) {
        if (!needsLogin(e.message)) {
          throw MediaToolError(friendlyMediaError(e.message));
        }
      } finally {
        await _deleteQuietly(cookies);
      }
    }
    throw LoginNeededError(
      '$site only shows this video to logged-in users. Log in to $site once in '
      'MDM\'s browser (you stay logged in), then share or paste the link again.',
      site,
    );
  }

  /// The site's login from MDM's browser as a cookies.txt file, or null.
  /// The caller deletes the file.
  Future<String?> siteCookies(String url) async =>
      writeSiteCookies(url, joinPath(await platform.appDataDir(), 'cookies'));

  /// The qualities of an HLS stream caught in the browser, read by MDM itself.
  /// Falls back to yt-dlp when it isn't plain HLS.
  Future<(MediaInfo, List<QualityChoice>)?> findStream(String url, Map<String, String> headers, String title) async {
    try {
      return await inspectHls(url, headers, title: title);
    } on EngineError catch (e) {
      if (e.kind == EngineErrorKind.media) {
        throw MediaToolError(e.message); // DRM and the like: yt-dlp can't help either
      }
      return null;
    } on FormatException {
      return null; // not HLS (DASH, or a page): yt-dlp's turn
    }
  }

  Future<MediaInfo> _youtube(String url) async {
    try {
      return await youtubeInfo(url);
    } catch (e) {
      throw MediaToolError('Could not read this YouTube video: $e');
    }
  }

  /// The engine, for asking about a link before downloading it.
  DownloadEngine get engine => _engine;

  /// The newest log lines of a download, for its details view.
  List<String> logOf(String id) => _logs[id] ?? const [];

  DownloadItem? byId(String id) {
    for (final i in items) {
      if (i.id == id) {
        return i;
      }
    }
    return null;
  }

  /// Asks for the permissions downloads need (notifications; storage on old
  /// Android). Call before the first download.
  Future<void> ensurePermissions() async {
    // The download doesn't wait for the answer (only for the notifications).
    unawaited(platform.requestNotifications());
    if (await platform.requestStorage()) {
      _downloadDir = await platform.downloadDir();
    }
  }

  /// Adds a download to the list and starts it when a slot is free.
  DownloadItem add({
    required String url,
    String? fileName,
    int? size,
    String? referrer,
    String? cookies,
    Map<String, String> headers = const {},
  }) {
    final item = DownloadItem(
      id: '${DateTime.now().microsecondsSinceEpoch}',
      url: url,
      fileName: fileName ?? resolveFileName(finalUrl: Uri.parse(url), originalUrl: Uri.parse(url)),
      dir: _downloadDir,
      createdAt: DateTime.now(),
      size: size,
      referrer: referrer,
      cookies: cookies,
      headers: headers,
      nameFromServer: fileName == null,
    );
    items.insert(0, item);
    _saveSoon();
    notifyListeners();
    _pump();
    return item;
  }

  /// Adds a video found on a web page, in the chosen quality.
  DownloadItem addMedia(MediaInfo info, QualityChoice choice, {required String pageUrl}) {
    MediaPart part(MediaFormat f) =>
        MediaPart(formatId: f.formatId, url: f.url, ext: f.ext, headers: f.headers, size: f.fileSize);
    final job = MediaJob(
      pageUrl: info.pageUrl.isEmpty ? pageUrl : info.pageUrl,
      title: info.title,
      thumbnail: info.thumbnail,
      container: choice.container,
      toMp3: choice.toMp3,
      formatSelector: choice.formatSelector,
      viaYtdlp: choice.viaYtdlp,
      viaHls: choice.hls,
      login: info.login,
      headers: info.headers,
      parts: choice.viaYtdlp
          ? const []
          : [
              if (choice.video != null) part(choice.video!),
              if (choice.audio != null) part(choice.audio!),
            ],
    );
    final ext = choice.toMp3 ? 'mp3' : choice.container;
    final item = DownloadItem(
      id: '${DateTime.now().microsecondsSinceEpoch}',
      url: job.pageUrl,
      fileName: '${sanitizeFileName(info.title)}.$ext',
      dir: _downloadDir,
      createdAt: DateTime.now(),
      size: choice.size,
      media: job,
    );
    items.insert(0, item);
    _saveSoon();
    notifyListeners();
    _pump();
    return item;
  }

  bool _isRunning(String id) => _tasks.containsKey(id) || _media.containsKey(id);

  void pause(String id) {
    final item = byId(id);
    if (item == null) {
      return;
    }
    final task = _tasks[id];
    final runner = _media[id];
    if (task != null) {
      task.pause(); // the status changes when it has stopped
    } else if (runner != null) {
      runner.pause();
    } else if (item.status == DownloadStatus.queued) {
      item.status = DownloadStatus.paused;
      _changed();
    }
  }

  void resume(String id) {
    final item = byId(id);
    if (item == null || _isRunning(id) || item.status == DownloadStatus.completed) {
      return;
    }
    item
      ..status = DownloadStatus.queued
      ..error = null;
    _changed();
    _pump();
  }

  void pauseAll() {
    for (final item in items) {
      pause(item.id);
    }
  }

  void resumeAll() {
    for (final item in items) {
      if (item.status == DownloadStatus.paused || item.status == DownloadStatus.failed) {
        resume(item.id);
      }
    }
  }

  /// Removes a download from the list, and its file too when [deleteFile].
  Future<void> remove(String id, {required bool deleteFile}) async {
    final item = byId(id);
    if (item == null) {
      return;
    }
    items.remove(item);
    _changed();
    final task = _tasks.remove(id);
    final runner = _media.remove(id);
    if (task != null) {
      task.cancel(deletePartial: true);
      await task.done;
    } else if (runner != null) {
      runner.cancel();
    } else if (item.status != DownloadStatus.completed && item.media == null) {
      await _deleteQuietly(item.checkpoint?.partFilePath ?? partPath(item.dir, item.fileName));
    }
    for (final part in item.media?.parts ?? const <MediaPart>[]) {
      await _deleteQuietly(part.path ?? '');
      for (final saved in part.prefetched.values) {
        await _deleteQuietly(saved);
      }
      final cp = part.checkpoint;
      if (cp != null) {
        await _deleteQuietly(cp.partFilePath);
      }
    }
    // yt-dlp's and the HLS downloader's leftovers are all named "<id>.…".
    if (item.media != null) {
      try {
        await for (final f in Directory(_partsDir).list()) {
          if (f is File && f.uri.pathSegments.last.startsWith('${item.id}.')) {
            await _deleteQuietly(f.path);
          }
        }
      } on FileSystemException {
        // The folder is gone: nothing left over.
      }
    }
    if (deleteFile && item.status == DownloadStatus.completed) {
      await _deleteQuietly(item.path);
    }
    _logs.remove(id);
    _updateService();
    _pump();
  }

  static Future<void> _deleteQuietly(String path) async {
    try {
      await File(path).delete();
    } on FileSystemException {
      // Already gone.
    }
  }

  /// Applies changed settings to running downloads.
  void updateSettings(void Function(Settings s) change) {
    change(settings);
    _engine.globalSpeedLimit = settings.speedLimitBytes;
    for (final task in _tasks.values) {
      task.maxConnections = settings.maxConnections;
    }
    for (final runner in _media.values) {
      runner.maxConnections = settings.maxConnections;
    }
    _changed();
    _pump();
  }

  /// MD5, SHA-1 or SHA-256 of a finished file, worked out away from the UI thread.
  Future<String> checksum(DownloadItem item, String algorithm) {
    final path = item.path;
    return Isolate.run(() async {
      final hash = switch (algorithm) {
        'MD5' => crypto.md5,
        'SHA-1' => crypto.sha1,
        _ => crypto.sha256,
      };
      final digest = await hash.bind(File(path).openRead()).first;
      return digest.toString();
    });
  }

  // ───────────────────────────── running downloads ─────────────────────────────

  void _pump() {
    // Away with pieces at iOS: nothing new starts until MDM takes them back.
    if (!ready || _away) {
      return;
    }
    var running = _tasks.length + _media.length;
    // Oldest first (the list shows the newest at the top).
    for (final item in items.reversed) {
      if (running >= settings.maxSimultaneous) {
        break;
      }
      if (item.status == DownloadStatus.queued && !_isRunning(item.id)) {
        _start(item);
        running++;
      }
    }
    _updateService();
  }

  void _start(DownloadItem item) {
    item
      ..status = DownloadStatus.running
      ..error = null;
    if (item.media != null) {
      _startMedia(item);
      return;
    }
    final request = DownloadRequest(
      url: item.url,
      dir: item.dir,
      fileName: item.nameFromServer ? null : item.fileName,
      referrer: item.referrer,
      cookies: item.cookies,
      headers: item.headers,
      maxConnections: settings.maxConnections,
    );
    final task = _engine.start(request, resume: item.checkpoint);
    _tasks[item.id] = task;
    task.events.listen((e) => _onEvent(item, e));
    task.done.then((o) => _onDone(item, task, o));
    _changed();
  }

  void _startMedia(DownloadItem item) {
    final runner = MediaRunner(
      item: item,
      engine: _engine,
      platform: platform,
      partsDir: _partsDir,
      maxConnections: settings.maxConnections,
      onChange: () {
        notifyListeners();
        _updateService();
      },
      onCheckpoint: _saveSoon,
      log: (m) => _addLog(item.id, m),
      findMedia: (url, headers) => findMedia(url, headers: headers),
      siteCookies: siteCookies,
    );
    _media[item.id] = runner;
    _changed();
    runner.run().then((o) => _onDone(item, runner, o));
  }

  void _onEvent(DownloadItem item, DownloadEvent e) {
    switch (e) {
      case DownloadStarted(:final info):
        item
          ..fileName = info.fileName
          ..dir = info.dir
          ..size = info.size
          ..resumable = info.resumable
          ..nameFromServer = false;
        _saveSoon();
      case DownloadProgressed(:final progress):
        item
          ..downloaded = progress.downloaded
          ..size = progress.size ?? item.size
          ..speed = progress.speed
          ..eta = progress.eta
          ..connections = progress.connections
          ..segments = progress.segments;
      case DownloadCheckpointed(:final checkpoint):
        item.checkpoint = checkpoint;
        _saveSoon();
      case DownloadRestarted(:final reason):
        item.checkpoint = null;
        _addLog(item.id, 'Started over: $reason');
      case DownloadLog(:final message):
        _addLog(item.id, message);
    }
    notifyListeners();
    _updateService();
  }

  void _addLog(String id, String line) {
    final log = _logs.putIfAbsent(id, () => []);
    log.add(line);
    if (log.length > 50) {
      log.removeAt(0);
    }
  }

  void _onDone(DownloadItem item, Object handle, DownloadOutcome outcome) {
    if (identical(_tasks[item.id], handle)) {
      _tasks.remove(item.id);
    }
    if (identical(_media[item.id], handle)) {
      _media.remove(item.id);
    }
    if (!items.contains(item)) {
      _pump();
      return; // removed while it ran
    }
    item
      ..speed = 0
      ..eta = null
      ..connections = const [];
    switch (outcome) {
      case DownloadCompleted(:final path, :final size):
        item
          ..status = DownloadStatus.completed
          ..fileName = path.split(Platform.pathSeparator).last
          ..size = size
          ..downloaded = size
          ..checkpoint = null
          ..completedAt = DateTime.now();
        platform.scanFile(path);
        platform.notify(id: _nextNotificationId++, title: 'Download complete', text: item.fileName);
      case DownloadPaused(:final checkpoint):
        item
          ..status = DownloadStatus.paused
          ..checkpoint = checkpoint ?? item.checkpoint;
      case DownloadCancelled():
        item.status = DownloadStatus.paused;
      case DownloadFailed(:final error, :final checkpoint):
        item
          ..status = DownloadStatus.failed
          ..error = error.message
          ..checkpoint = checkpoint ?? item.checkpoint;
        platform.notify(id: _nextNotificationId++, title: 'Download failed', text: '${item.fileName}: ${error.message}');
    }
    if (item.checkpoint != null) {
      item.downloaded = item.checkpoint!.downloaded;
    }
    _save();
    notifyListeners();
    _pump();
  }

  // ───────────────────────────── iPhone: background downloads ─────────────────────────────
  //
  // iOS suspends MDM soon after it leaves the screen. Just before that, while
  // MDM is "inactive" (iOS delays pieces started later), the unfinished pieces
  // go to iOS's background downloader; once MDM is hidden its own connections
  // stop. On return, or when iOS says every piece has finished, MDM takes the
  // finished pieces back and carries on from there.

  AppLifecycleListener? _lifecycle;
  AppLifecycleState? _lastState;

  /// iOS may hold pieces of ours.
  bool _handedOff = false;

  /// MDM left the screen while iOS held them (its own downloads stopped).
  bool _away = false;
  Set<String> _handoffJobs = {};
  final Set<String> _heldForHandoff = {};
  Future<void>? _takingBack;

  String get _handoffDir => joinPath(_partsDir, 'handoff');

  /// The hand-off's state, for the lab's reports.
  @visibleForTesting
  String get handoffState => 'handedOff=$_handedOff away=$_away jobs=$_handoffJobs held=$_heldForHandoff '
      'takingBack=${_takingBack != null} last=$_lastState';

  void _watchLifecycle() {
    _lifecycle ??= AppLifecycleListener(onStateChange: _onLifecycle);
    _lastState = WidgetsBinding.instance.lifecycleState;
    platform.handoffDone.listen((_) {
      if (_handedOff && _away) {
        unawaited(_takeBack()); // finish them now, while iOS lets MDM run
      }
    });
    // Pieces from before MDM was closed are taken back on the screen.
    _handedOff = true;
    _away = true;
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      unawaited(_takeBack());
    }
  }

  void _onLifecycle(AppLifecycleState state) {
    final last = _lastState;
    _lastState = state;
    if (state == AppLifecycleState.inactive && last == AppLifecycleState.resumed) {
      if (!_handedOff && _takingBack == null) {
        unawaited(_handOff());
      }
    } else if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused) {
      if (_handedOff && !_away) {
        _leave();
      }
    } else if (state == AppLifecycleState.resumed && _handedOff) {
      unawaited(_takeBack());
    }
  }

  Future<void> _handOff() async {
    final pieces = <HandoffPiece>[];
    final jobs = <String>{};
    for (final id in _tasks.keys) {
      final item = byId(id);
      final cp = item?.checkpoint;
      if (item == null || cp == null || !cp.resumable || cp.size == null) {
        continue;
      }
      final headers = {
        'User-Agent': _engine.config.userAgent,
        ...item.headers,
        if (item.referrer != null && item.referrer!.isNotEmpty) 'Referer': item.referrer!,
        if (item.cookies != null && item.cookies!.isNotEmpty) 'Cookie': item.cookies!,
      };
      final ranges = unfinishedRanges(cp.segments);
      for (var r = 0; r < ranges.length; r++) {
        pieces.add(HandoffPiece(
          job: id,
          index: r,
          url: cp.finalUrl,
          headers: headers,
          path: cp.partFilePath,
          from: ranges[r].$1,
          to: ranges[r].$2,
          write: true,
        ));
      }
      if (ranges.isNotEmpty) {
        jobs.add(id);
      }
    }
    for (final MapEntry(key: id, value: runner) in _media.entries) {
      final more = runner.handoffPieces(_handoffDir);
      if (more.isNotEmpty) {
        pieces.addAll(more);
        jobs.add(id);
      }
    }
    if (pieces.isEmpty) {
      return;
    }
    _handedOff = true;
    _handoffJobs = jobs;
    final started = await platform.handOff(pieces);
    for (final id in jobs) {
      final mine = pieces.where((p) => p.job.split('#').first == id).length;
      _addLog(id, started == 0
          ? 'MDM left the screen; iOS\'s background downloader did not take the pieces.'
          : 'MDM left the screen: $mine pieces went to iOS\'s background downloader.');
    }
    if (started == 0 && !_away) {
      _handedOff = false;
      _handoffJobs = {};
    }
  }

  /// MDM is off the screen: its own connections stop (iOS has the pieces).
  void _leave() {
    _away = true;
    for (final id in _handoffJobs) {
      if (_isRunning(id)) {
        _heldForHandoff.add(id);
        pause(id);
      }
    }
  }

  Future<void> _takeBack() => _takingBack ??= _doTakeBack().whenComplete(() => _takingBack = null);

  Future<void> _doTakeBack() async {
    final adopt = _away;
    _handedOff = false;
    // Downloads still stopping save their progress first.
    for (var i = 0; i < 200 && _heldForHandoff.any(_isRunning); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final done = await platform.handBack();
    _away = false;
    _handoffJobs = {};
    // Back before MDM's own downloads stopped: they carried on themselves.
    final used = adopt ? _adopt(done) : const <String>{};
    for (final p in done) {
      if (!p.write && !used.contains(p.path)) {
        await _deleteQuietly(p.path);
      }
    }
    for (final id in _heldForHandoff) {
      final item = byId(id);
      if (item != null && item.status == DownloadStatus.paused) {
        item.status = DownloadStatus.queued;
      }
    }
    _heldForHandoff.clear();
    if (done.isNotEmpty) {
      final count = {for (final p in done) p.job.split('#').first};
      for (final id in count) {
        _addLog(id, 'iOS downloaded ${done.where((p) => p.job.split('#').first == id).length} pieces while MDM was away.');
      }
      _save();
    }
    notifyListeners();
    _pump();
  }

  /// Puts pieces iOS finished into their downloads' saved progress. Returns
  /// the stream piece files now in use.
  Set<String> _adopt(List<HandoffPiece> done) {
    final used = <String>{};
    final byJob = <String, List<HandoffPiece>>{};
    for (final p in done) {
      (byJob[p.job] ??= []).add(p);
    }
    for (final MapEntry(key: job, value: pieces) in byJob.entries) {
      final hash = job.indexOf('#');
      final item = byId(hash < 0 ? job : job.substring(0, hash));
      if (item == null || item.status == DownloadStatus.completed) {
        continue;
      }
      final ranges = [
        for (final p in pieces)
          if (p.write && p.from != null && p.to != null) (p.from!, p.to!),
      ];
      if (hash < 0) {
        final cp = item.checkpoint;
        if (cp != null && pieces.every((p) => p.path == cp.partFilePath)) {
          item.checkpoint = checkpointWith(cp, ranges);
          item.downloaded = item.checkpoint!.downloaded;
        }
        continue;
      }
      final parts = item.media?.parts ?? const <MediaPart>[];
      final i = int.tryParse(job.substring(hash + 1)) ?? -1;
      if (i < 0 || i >= parts.length || parts[i].done) {
        continue;
      }
      final part = parts[i];
      if (item.media!.viaHls) {
        for (final p in pieces) {
          if (!p.write && p.index >= part.segmentsDone) {
            part.prefetched[p.index] = p.path;
            used.add(p.path);
          }
        }
        continue;
      }
      final cp = part.checkpoint;
      final path = pieces.first.path;
      final name = part.fileNameFor(item.id);
      if (cp != null && cp.partFilePath == path) {
        part.checkpoint = checkpointWith(cp, ranges);
      } else if (cp == null && part.size != null && path == partPath(_partsDir, name)) {
        // A stream that hadn't started: its first progress.
        part.checkpoint = Checkpoint(
          url: part.url,
          finalUrl: part.url,
          fileName: name,
          dir: _partsDir,
          size: part.size,
          resumable: true,
          segments: markWritten([SegState(0, 0, part.size!)], ranges),
        );
      }
    }
    return used;
  }

  // ───────────────────────────── background service ─────────────────────────────

  /// Shows overall progress in the background notification (at most once a second).
  void _updateService() {
    if (_tasks.isEmpty && _media.isEmpty) {
      _serviceTimer?.cancel();
      _serviceTimer = null;
      if (_serviceShown) {
        _serviceShown = false;
        platform.hideActive();
      }
      return;
    }
    if (_serviceTimer != null) {
      return;
    }
    _serviceTimer = Timer(_serviceShown ? const Duration(seconds: 1) : Duration.zero, () {
      _serviceTimer = null;
      if (_tasks.isEmpty && _media.isEmpty) {
        return;
      }
      final running = items.where((i) => _isRunning(i.id)).toList();
      var done = 0;
      var total = 0;
      var known = true;
      var speed = 0.0;
      for (final i in running) {
        speed += i.speed;
        done += i.downloaded;
        if (i.size == null) {
          known = false;
        } else {
          total += i.size!;
        }
      }
      final percent = known && total > 0 ? (done * 100 ~/ total).clamp(0, 100) : null;
      _serviceShown = true;
      platform.showActive(
        title: running.length == 1 ? running.first.fileName : 'Downloading ${running.length} files',
        text: [
          if (percent != null) '$percent%',
          formatBytes(done),
          if (speed > 0) formatSpeed(speed),
        ].join(' · '),
        progress: percent,
      );
    });
  }

  // ───────────────────────────── saving ─────────────────────────────

  void _changed() {
    _saveSoon();
    notifyListeners();
  }

  void _saveSoon() {
    _saveTimer ??= Timer(const Duration(seconds: 1), _save);
  }

  Future<void>? _saving;

  Future<void> _save() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    final json = jsonEncode({
      'version': 1,
      'settings': settings.toJson(),
      'items': [for (final i in items) i.toJson()],
    });
    // One write at a time; the newest content wins.
    final previous = _saving;
    final current = () async {
      await previous;
      final tmp = File('${_store.path}.tmp');
      await tmp.writeAsString(json, flush: true);
      await tmp.rename(_store.path);
    }();
    _saving = current;
    try {
      await current;
    } on FileSystemException catch (e) {
      debugPrint('Could not save the download list: ${e.message}');
    }
  }

  /// Saves now (for tests and before the app goes away).
  Future<void> flush() => _save();

  Future<void> _load() async {
    try {
      if (!await _store.exists()) {
        return;
      }
      final j = jsonDecode(await _store.readAsString()) as Map<String, dynamic>;
      settings = Settings.fromJson(j['settings'] as Map<String, dynamic>? ?? const {});
      items
        ..clear()
        ..addAll([
          for (final i in j['items'] as List<dynamic>? ?? const []) DownloadItem.fromJson(i as Map<String, dynamic>),
        ]);
    } catch (e) {
      // A damaged file should not stop the app: start with an empty list.
      debugPrint('Could not read the download list: $e');
    }
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    _serviceTimer?.cancel();
    for (final task in _tasks.values) {
      task.pause();
    }
    for (final runner in _media.values) {
      runner.pause();
    }
    _engine.close();
    super.dispose();
  }
}
