import 'dart:async';
import 'dart:io';

import '../data/download_item.dart';
import '../engine/engine.dart';
import '../engine/names.dart';
import '../platform/platform_bridge.dart';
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
  });

  final DownloadItem item;
  final DownloadEngine engine;
  final PlatformBridge platform;
  final String partsDir;
  final void Function() onChange;
  final void Function() onCheckpoint;
  final void Function(String message) log;
  int _maxConnections;

  DownloadTask? _task;
  bool _stopRequested = false;
  bool _cancelled = false;

  MediaJob get job => item.media!;

  void pause() {
    _stopRequested = true;
    _task?.pause();
    if (job.viaYtdlp) {
      platform.ytdlpCancel(item.id);
    }
  }

  void cancel() {
    _cancelled = true;
    _stopRequested = true;
    _task?.cancel(deletePartial: true);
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
      final path = job.viaYtdlp ? await _runYtdlp() : await _runParts();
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

  Future<String> _runYtdlp() async {
    await Directory(item.dir).create(recursive: true);
    final out = _finalPath();
    final target = job.toMp3 ? joinPath(partsDir, '${item.id}.audio') : out;
    final sub = platform.ytdlpProgress.where((p) => p.id == item.id).listen(_onYtdlpProgress);
    try {
      await platform.ytdlpDownload(
        id: item.id,
        url: job.pageUrl,
        format: job.formatSelector,
        output: target,
        headers: job.headers,
        merge: job.formatSelector.contains('+') ? job.container : null,
      );
    } finally {
      await sub.cancel();
    }
    if (_stopRequested) {
      throw _Stop();
    }
    if (job.toMp3) {
      await _ffmpeg('Converting to MP3…', ['-y', '-i', target, '-vn', '-c:a', 'libmp3lame', '-q:a', '2', out]);
      await _delete(target);
    }
    return out;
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
      await _ffmpeg('Joining video and sound…', [
        '-y', '-i', paths[0], '-i', paths[1], //
        '-map', '0:v:0', '-map', '1:a:0', '-c', 'copy', out,
      ]);
    } else if (job.toMp3) {
      await _ffmpeg('Converting to MP3…', ['-y', '-i', paths[0], '-vn', '-c:a', 'libmp3lame', '-q:a', '2', out]);
    } else if (job.parts.single.ext == 'm4a' || job.container == 'm4a') {
      // Sound-only streams are often stored in pieces; tidy them into a normal M4A.
      await _ffmpeg('Finishing…', ['-y', '-i', paths[0], '-vn', '-c', 'copy', out]);
    } else {
      await _move(paths[0], out);
    }
    for (final p in paths) {
      await _delete(p);
    }
    return out;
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
        fileName: '${item.id}.${part.formatId}.${part.ext}'.replaceAll(RegExp(r'[^\w.\-]'), '_'),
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
    final info = MediaInfo.fromYtdlpJson(await platform.extract(job.pageUrl, headers: job.headers));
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

  // ───────────────────────────── finishing ─────────────────────────────

  Future<void> _ffmpeg(String stage, List<String> args) async {
    item
      ..stage = stage
      ..speed = 0
      ..eta = null
      ..connections = const [];
    onChange();
    final (code, output) = await platform.ffmpeg(args);
    if (code != 0) {
      final last = output.trim().split('\n').where((l) => l.trim().isNotEmpty).lastOrNull ?? 'unknown error';
      throw MediaToolError('FFmpeg failed: $last');
    }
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
  if (lower.contains('unable to download webpage') || lower.contains('network') || lower.contains('timed out')) {
    return 'Could not reach the website. Check the internet connection.';
  }
  final errorLine = message.split('\n').where((l) => l.startsWith('ERROR:')).lastOrNull;
  return (errorLine ?? message).replaceFirst('ERROR: ', '').trim();
}
