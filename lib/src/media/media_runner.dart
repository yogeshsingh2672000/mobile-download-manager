import 'dart:async';
import 'dart:io';

import '../data/download_item.dart';
import '../data/handoff.dart';
import '../engine/engine.dart';
import '../engine/names.dart';
import '../platform/platform_bridge.dart';
import 'hls.dart';
import 'media_info.dart';
import 'media_job.dart';

/// Downloads one video found on a web page and turns it into one file.
///
/// Plain-file streams go through MDM's engine (several connections, resumable),
/// video first, then sound, refreshing their addresses when they expire; FFmpeg
/// then joins them. Streams made of many small pieces are left to yt-dlp.
class MediaRunner {
  MediaRunner({
    required this.item,
    required this.engine,
    required this.platform,
    required this.partsDir,
    required this._maxConnections,
    required this.onChange,
    required this.onCheckpoint,
    required this.log,
    required this.findMedia,
    required this.siteCookies,
  });

  final DownloadItem item;

  /// The site's login from MDM's browser as a cookies.txt file (deleted after use).
  final Future<String?> Function(String url) siteCookies;
  final DownloadEngine engine;
  final PlatformBridge platform;
  final String partsDir;
  final void Function() onChange;
  final void Function() onCheckpoint;
  final void Function(String message) log;

  /// Asks again what the page has (yt-dlp, or the YouTube library on iPhone),
  /// for fresh stream addresses.
  final Future<MediaInfo> Function(String url, Map<String, String> headers) findMedia;
  int _maxConnections;

  DownloadTask? _task;
  HlsDownload? _hls;
  int _hlsPart = -1;

  /// The piece lists of this video's HLS streams, by part (for [handoffPieces]).
  final Map<int, HlsMedia> _playlists = {};
  bool _stopRequested = false;
  bool _cancelled = false;

  MediaJob get job => item.media!;

  void pause() {
    _stopRequested = true;
    _task?.pause();
    _hls?.stop();
    if (job.viaYtdlp) {
      platform.ytdlpCancel(item.id);
    }
  }

  void cancel() {
    _cancelled = true;
    _stopRequested = true;
    _task?.cancel(deletePartial: true);
    _hls?.stop();
    if (job.viaYtdlp) {
      platform.ytdlpCancel(item.id);
    }
  }

  set maxConnections(int n) {
    _maxConnections = n;
    _task?.maxConnections = n;
  }

  Future<DownloadOutcome> run() async {
    try {
      final path = job.viaYtdlp
          ? await _runYtdlp()
          : job.viaHls
              ? await _runHls()
              : await _runParts();
      if (_stopRequested) {
        return _stopped();
      }
      item.stage = null;
      return DownloadCompleted(path, await File(path).length());
    } on _Stop {
      return _stopped();
    } on MediaToolError catch (e) {
      if (_stopRequested) {
        return _stopped();
      }
      return DownloadFailed(EngineError(EngineErrorKind.media, friendlyMediaError(e.message)), null);
    } on EngineError catch (e) {
      return DownloadFailed(e, null);
    } on FileSystemException catch (e) {
      return DownloadFailed(EngineError.disk(e.message), null);
    } finally {
      item.stage = null;
    }
  }

  DownloadOutcome _stopped() => _cancelled ? const DownloadCancelled() : const DownloadPaused(null);

  /// The final file name, chosen once from the video's title.
  String _finalPath() {
    if (item.nameFromServer) {
      final ext = job.toMp3 ? 'mp3' : job.container;
      item
        ..fileName = uniqueFileName(item.dir, '${sanitizeFileName(job.title)}.$ext')
        ..nameFromServer = false;
      onCheckpoint();
    }
    return joinPath(item.dir, item.fileName);
  }

  // ───────────────────────────── yt-dlp downloads ─────────────────────────────

  /// yt-dlp works in MDM's own folder (its hundreds of temporary pieces would
  /// keep the phone's media scanner busy in Download/MDM); the finished file
  /// is moved there at the end.
  Future<String> _runYtdlp() async {
    final target = joinPath(partsDir, '${item.id}.ytdlp.${job.toMp3 ? 'audio' : job.container}');
    for (var attempt = 1;; attempt++) {
      try {
        await _ytdlpOnce(target);
        break;
      } on MediaToolError catch (e) {
        // yt-dlp gave up on a passing problem (server busy, connection lost):
        // it picks up where it stopped, so try again after a pause.
        if (_stopRequested || attempt >= 4 || !_passing(e.message)) {
          rethrow;
        }
        final wait = Duration(seconds: 10 * attempt);
        log('yt-dlp stopped (${e.message.split('\n').first.trim()}). Resuming in ${wait.inSeconds} s.');
        item.stage = 'Server busy, resuming…';
        onChange();
        await Future<void>.delayed(wait);
        item.stage = null;
        if (_stopRequested) {
          throw _Stop();
        }
      }
    }
    if (_stopRequested) {
      throw _Stop();
    }
    await Directory(item.dir).create(recursive: true);
    final out = _finalPath();
    if (job.toMp3) {
      await _finishing('Converting to MP3…', () => platform.toMp3(target, out));
      await _delete(target);
    } else if (platform.appleMediaOnly &&
        (await streamKind(target) != StreamKind.other || await _fragmented(target))) {
      // iPhone: yt-dlp can't finish files there (no FFmpeg). MPEG-TS and
      // fragmented MP4 become normal MP4s that Photos and every player open.
      await _finishing('Finishing…', () => platform.remux(target, out));
      await _delete(target);
    } else {
      await _finishing('Finishing…', () => _move(target, out));
    }
    return out;
  }

  Future<void> _ytdlpOnce(String target) async {
    final sub = platform.ytdlpProgress.where((p) => p.id == item.id).listen(_onYtdlpProgress);
    final cookies = job.login ? await siteCookies(job.pageUrl) : null;
    try {
      await platform.ytdlpDownload(
        id: item.id,
        url: job.pageUrl,
        format: job.formatSelector,
        output: target,
        headers: job.headers,
        cookies: cookies,
        merge: job.formatSelector.contains('+') ? job.container : null,
      );
    } finally {
      await sub.cancel();
      if (cookies != null) {
        await _delete(cookies);
      }
    }
  }

  static bool _passing(String message) {
    final m = message.toLowerCase();
    return RegExp(r'http error (5\d\d|429)').hasMatch(m) ||
        m.contains('timed out') ||
        m.contains('connection') ||
        m.contains('giving up after') ||
        m.contains('unavailable fragment') ||
        m.contains('errno 2');
  }

  static final _sizePattern = RegExp(r'of\s+~?\s*([\d.]+)\s*([KMGT]?i?B)', caseSensitive: false);
  static final _speedPattern = RegExp(r'at\s+([\d.]+)\s*([KMGT]?i?B)/s', caseSensitive: false);

  void _onYtdlpProgress(YtdlpProgress p) {
    final size = _parseBytes(_sizePattern.firstMatch(p.line));
    if (size != null) {
      item.size = size;
    }
    if (item.size != null) {
      item.downloaded = (item.size! * p.percent / 100).round();
    }
    item
      ..speed = (_parseBytes(_speedPattern.firstMatch(p.line)) ?? 0).toDouble()
      ..eta = p.etaSeconds > 0 ? Duration(seconds: p.etaSeconds) : null;
    onChange();
  }

  static int? _parseBytes(RegExpMatch? m) {
    if (m == null) {
      return null;
    }
    final value = double.tryParse(m.group(1)!);
    if (value == null) {
      return null;
    }
    final unit = m.group(2)!.toUpperCase();
    final scale = switch (unit[0]) {
      'K' => 1024,
      'M' => 1024 * 1024,
      'G' => 1024 * 1024 * 1024,
      'T' => 1024 * 1024 * 1024 * 1024,
      _ => 1,
    };
    return (value * scale).round();
  }

  // ───────────────────────────── MDM's HLS downloads ─────────────────────────────

  /// A stream caught in the browser: MDM fetches the pieces itself (8 at a
  /// time, with the page's headers), decrypts and repairs them, then FFmpeg
  /// turns the result into an MP4.
  Future<String> _runHls() async {
    final client = HttpClient();
    final speedClock = Stopwatch()..start();
    var speedBytes = item.downloaded;
    try {
      if (Platform.isIOS) {
        await _readPlaylists(client);
      }
      for (var i = 0; i < job.parts.length; i++) {
        final part = job.parts[i];
        if (part.done && part.path != null && File(part.path!).existsSync()) {
          continue;
        }
        if (part.path == null || !File(part.path!).existsSync()) {
          part
            ..segmentsDone = 0
            ..bytesDone = 0
            ..path = joinPath(partsDir, '${item.id}.${i == 0 ? 'video' : 'audio'}.ts');
        }
        final download = HlsDownload(
          client: client,
          playlist: Uri.parse(part.url),
          headers: part.headers,
          outputPath: part.path!,
          doneSegments: part.segmentsDone,
          doneBytes: part.bytesDone,
          connections: _maxConnections,
          decryptor: platform.aesDecrypt,
          onLog: log,
          prefetched: part.prefetched,
          onPlaylist: (media) => _playlists[i] = media,
          onProgress: (p) {
            part
              ..segmentsDone = p.done
              ..bytesDone = p.bytes;
            final others = job.parts.where((o) => !identical(o, part)).fold<int>(0, (sum, o) => sum + o.bytesDone);
            final estimate = p.done == 0 ? null : (p.bytes / p.done * p.total).round();
            item
              ..downloaded = others + p.bytes
              ..size = estimate == null ? item.size : others + estimate;
            final seconds = speedClock.elapsedMilliseconds / 1000;
            if (seconds >= 1) {
              item.speed = (item.downloaded - speedBytes) / seconds;
              speedBytes = item.downloaded;
              speedClock
                ..reset()
                ..start();
              final size = item.size;
              item.eta = (size != null && item.speed > 1)
                  ? Duration(seconds: ((size - item.downloaded) / item.speed).round().clamp(0, 1 << 30))
                  : null;
            }
            onChange();
            onCheckpoint();
          },
        );
        _hls = download;
        _hlsPart = i;
        final finished = await download.run();
        _hls = null;
        _hlsPart = -1;
        if (!finished || _stopRequested) {
          throw _Stop();
        }
        part.done = true;
        onCheckpoint();
      }
    } finally {
      client.close(force: true);
    }
    await Directory(item.dir).create(recursive: true);
    final out = _finalPath();
    final paths = [for (final p in job.parts) p.path!];
    if (paths.length >= 2) {
      await _finishing('Joining video and sound…', () => platform.joinVideoAudio(paths[0], paths[1], out));
    } else {
      try {
        await _finishing('Finishing…', () => platform.remux(paths[0], out));
      } on MediaToolError catch (e) {
        // FFmpeg couldn't rewrite it: keep the stream as it came rather than
        // lose the download (.ts plays in VLC, MX Player and most players).
        log('Could not turn the stream into an MP4 (${e.message}); kept it as .ts.');
        await _delete(out);
        final ts = _withExtension('ts');
        await _move(paths[0], ts);
        return ts;
      }
    }
    for (final p in paths) {
      await _delete(p);
    }
    return out;
  }

  /// Renames the download (not yet saved) to another extension.
  String _withExtension(String ext) {
    final (stem, _) = splitExtension(item.fileName);
    item.fileName = uniqueFileName(item.dir, '$stem.$ext');
    onCheckpoint();
    return joinPath(item.dir, item.fileName);
  }

  // ───────────────────────────── MDM-engine downloads ─────────────────────────────

  Future<String> _runParts() async {
    for (final part in job.parts) {
      if (part.done && part.path != null && File(part.path!).existsSync()) {
        continue;
      }
      part.done = false;
      await _downloadPart(part);
    }
    _updateTotals();
    await Directory(item.dir).create(recursive: true);
    final out = _finalPath();
    final paths = [for (final p in job.parts) p.path!];
    if (paths.length >= 2) {
      await _finishing('Joining video and sound…', () => platform.joinVideoAudio(paths[0], paths[1], out));
    } else if (job.toMp3) {
      await _finishing('Converting to MP3…', () => platform.toMp3(paths[0], out));
    } else if (job.parts.single.ext == 'm4a' || job.container == 'm4a') {
      // Sound-only streams are often stored in pieces; tidy them into a normal M4A.
      await _finishing('Finishing…', () => platform.tidyAudio(paths[0], out));
    } else if (await _fragmented(paths[0])) {
      // Streaming-style MP4 (Instagram, DASH): its header says 0:00 in some
      // galleries. Re-pack it as a normal MP4, no re-encoding.
      try {
        await _finishing('Finishing…', () => platform.remux(paths[0], out));
      } on MediaToolError catch (e) {
        log('Kept the file as it came (${e.message}).');
        await _delete(out);
        await _move(paths[0], out);
      }
    } else {
      await _move(paths[0], out);
    }
    for (final p in paths) {
      await _delete(p);
    }
    return out;
  }

  /// An MP4 stored as fragments (its moov box holds an mvex box).
  static Future<bool> _fragmented(String path) async {
    try {
      final file = await File(path).open();
      try {
        final head = await file.read(1 << 20);
        final text = String.fromCharCodes(head);
        return text.contains('ftyp') && text.contains('mvex');
      } finally {
        await file.close();
      }
    } on FileSystemException {
      return false;
    }
  }

  int get _doneBytes => job.parts.where((p) => p.done).fold(0, (sum, p) => sum + (p.size ?? 0));

  void _updateTotals() {
    if (job.parts.every((p) => p.size != null)) {
      item.size = job.parts.fold<int>(0, (sum, p) => sum + p.size!);
    }
  }

  Future<void> _downloadPart(MediaPart part) async {
    var refreshes = 0;
    while (true) {
      if (_stopRequested) {
        throw _Stop();
      }
      final headers = Map<String, String>.of(part.headers)..removeWhere((k, _) => k.toLowerCase() == 'user-agent');
      final userAgent = part.headers.entries.where((e) => e.key.toLowerCase() == 'user-agent').map((e) => e.value).firstOrNull;
      final request = DownloadRequest(
        url: part.url,
        dir: partsDir,
        fileName: part.fileNameFor(item.id),
        headers: headers,
        userAgent: userAgent,
        maxConnections: _maxConnections,
        overwrite: true,
      );
      final saved = part.checkpoint;
      final resume = saved == null
          ? null
          : Checkpoint(
              url: part.url,
              finalUrl: part.url,
              fileName: saved.fileName,
              dir: saved.dir,
              size: saved.size,
              resumable: saved.resumable,
              etag: saved.etag,
              lastModified: saved.lastModified,
              contentType: saved.contentType,
              segments: saved.segments,
            );
      final task = engine.start(request, resume: resume);
      _task = task;
      final before = _doneBytes;
      final sub = task.events.listen((e) {
        switch (e) {
          case DownloadStarted(:final info):
            part.size = info.size ?? part.size;
            _updateTotals();
          case DownloadProgressed(:final progress):
            item
              ..downloaded = before + progress.downloaded
              ..speed = progress.speed
              ..eta = progress.eta
              ..connections = progress.connections
              ..segments = progress.segments;
            onChange();
          case DownloadCheckpointed(:final checkpoint):
            part.checkpoint = checkpoint;
            onCheckpoint();
          case DownloadLog(:final message):
            log(message);
          case DownloadRestarted():
            part.checkpoint = null;
        }
      });
      final outcome = await task.done;
      await sub.cancel();
      _task = null;
      switch (outcome) {
        case DownloadCompleted(:final path, :final size):
          part
            ..done = true
            ..path = path
            ..size = size
            ..checkpoint = null;
          onCheckpoint();
          return;
        case DownloadPaused(:final checkpoint):
          part.checkpoint = checkpoint ?? part.checkpoint;
          throw _Stop();
        case DownloadCancelled():
          throw _Stop();
        case DownloadFailed(:final error, :final checkpoint):
          part.checkpoint = checkpoint ?? part.checkpoint;
          if (_stopRequested) {
            throw _Stop();
          }
          final expired = error.kind == EngineErrorKind.linkExpired ||
              error.kind == EngineErrorKind.notFound ||
              error.kind == EngineErrorKind.tooManyRetries;
          if (expired && refreshes < 2) {
            refreshes++;
            log('The stream address expired; asking yt-dlp for a fresh one.');
            await _refreshAddresses();
            continue;
          }
          throw error;
      }
    }
  }

  /// Stream addresses expire after some hours; get current ones for the same streams.
  Future<void> _refreshAddresses() async {
    final info = await findMedia(job.pageUrl, job.headers);
    for (final part in job.parts) {
      final fresh = info.formats.where((f) => f.formatId == part.formatId).firstOrNull;
      if (fresh == null) {
        throw const MediaToolError('This video changed since it was added. Add it again.');
      }
      part
        ..url = fresh.url
        ..headers = fresh.headers;
    }
    onCheckpoint();
  }

  // ───────────────────────────── iPhone: background pieces ─────────────────────────────

  /// The piece lists of all unfinished streams, so the sound's pieces can go
  /// to iOS too while the video downloads.
  Future<void> _readPlaylists(HttpClient client) async {
    for (var i = 0; i < job.parts.length; i++) {
      final part = job.parts[i];
      if (part.done || _playlists.containsKey(i)) {
        continue;
      }
      try {
        final media = await fetchHlsPlaylist(client, Uri.parse(part.url), part.headers);
        if (media is HlsMedia) {
          _playlists[i] = media;
        }
      } on Object {
        // HlsDownload reads it again and reports problems.
      }
    }
  }

  /// What this video still needs, as pieces for iOS's background downloader
  /// (see handoff.dart). yt-dlp downloads stay with yt-dlp.
  List<HandoffPiece> handoffPieces(String handoffDir) {
    if (job.viaYtdlp) {
      return const [];
    }
    final pieces = <HandoffPiece>[];
    for (var i = 0; i < job.parts.length; i++) {
      final part = job.parts[i];
      if (part.done) {
        continue;
      }
      final key = '${item.id}#$i';
      final headers = {
        if (!part.headers.keys.any((k) => k.toLowerCase() == 'user-agent')) 'User-Agent': engine.config.userAgent,
        ...part.headers,
      };
      if (job.viaHls) {
        final media = _playlists[i];
        if (media == null) {
          continue;
        }
        final from = _hlsPart == i ? _hls!.doneSegments : part.segmentsDone;
        for (var k = from; k < media.segments.length; k++) {
          if (part.prefetched.containsKey(k)) {
            continue;
          }
          final s = media.segments[k];
          final range = s.range;
          pieces.add(HandoffPiece(
            job: key,
            index: k,
            url: s.uri.toString(),
            headers: headers,
            path: joinPath(handoffDir, '${item.id}.$i.$k'),
            from: range?.$1,
            to: range == null ? null : range.$1 + range.$2,
          ));
        }
        continue;
      }
      // MDM's engine: the bytes not on disk yet, written straight into the partial file.
      final cp = part.checkpoint;
      final List<SegState> segments;
      final String path;
      final bool create;
      if (cp != null && cp.resumable && cp.size != null) {
        segments = cp.segments;
        path = cp.partFilePath;
        create = false;
      } else if (cp == null && part.size != null) {
        segments = [SegState(0, 0, part.size!)]; // not started yet
        path = partPath(partsDir, part.fileNameFor(item.id));
        create = true;
      } else {
        continue;
      }
      final ranges = unfinishedRanges(segments);
      for (var r = 0; r < ranges.length; r++) {
        pieces.add(HandoffPiece(
          job: key,
          index: r,
          url: part.url,
          headers: headers,
          path: path,
          from: ranges[r].$1,
          to: ranges[r].$2,
          write: true,
          create: create,
        ));
      }
    }
    return pieces;
  }

  // ───────────────────────────── finishing ─────────────────────────────

  Future<void> _finishing(String stage, Future<void> Function() work) async {
    item
      ..stage = stage
      ..speed = 0
      ..eta = null
      ..connections = const [];
    onChange();
    await work();
  }

  static Future<void> _move(String from, String to) async {
    try {
      await File(from).rename(to);
    } on FileSystemException {
      // Different storage areas: copy, then remove the original.
      await File(from).copy(to);
      await _delete(from);
    }
  }

  static Future<void> _delete(String path) async {
    try {
      await File(path).delete();
    } on FileSystemException {
      // Already gone.
    }
  }
}

class _Stop implements Exception {}

/// yt-dlp's errors, in words a person understands.
String friendlyMediaError(String message) {
  final lower = message.toLowerCase();
  if (lower.contains('unsupported url')) {
    return 'MDM could not find a video on this page.';
  }
  if (lower.contains('private video') || lower.contains('sign in') || lower.contains('login required')) {
    return 'This video needs a login to watch.';
  }
  if (lower.contains('drm')) {
    return 'This video is protected (DRM), so it cannot be downloaded.';
  }
  // Sites that only answer real browsers (yt-dlp can't imitate one on a phone).
  if (lower.contains('impersonat') || lower.contains('cloudflare') || lower.contains('captcha')) {
    return 'This site blocks download apps. Open it in MDM\'s browser and play the video: MDM catches it.';
  }
  // The site answered, but with an error: say what it said, not "no internet".
  final status = RegExp(r'HTTP Error (\d{3})').firstMatch(message)?.group(1);
  if (status == '404' || status == '410') {
    return 'This link no longer exists (HTTP $status).';
  }
  if (status == '401' || status == '403') {
    return 'The website refused the download (HTTP $status). Open it in MDM\'s browser and play the video: MDM catches it.';
  }
  if (status != null && status.startsWith('5')) {
    return 'The website has a problem right now (HTTP $status). Try again later.';
  }
  if (lower.contains('unable to download webpage') || lower.contains('network') || lower.contains('timed out')) {
    return 'Could not reach the website. Check the internet connection.';
  }
  final errorLine = message.split('\n').where((l) => l.startsWith('ERROR:')).lastOrNull;
  return (errorLine ?? message).replaceFirst('ERROR: ', '').trim();
}
