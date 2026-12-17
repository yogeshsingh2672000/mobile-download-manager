import 'dart:io';

import 'errors.dart';
import 'names.dart';
import 'segments.dart';

/// Engine-wide settings.
class EngineConfig {
  const EngineConfig({
    this.userAgent = defaultUserAgent,
    this.connectTimeout = const Duration(seconds: 30),
    this.readTimeout = const Duration(seconds: 60),
    this.maxRetries = 20,
    this.retryDelay = const Duration(seconds: 1),
    this.minSegmentSize = 512 * 1024,
    this.checkpointInterval = const Duration(seconds: 2),
    this.perServerLimit,
    this.globalSpeedLimit = 0,
    this.freeSpace,
  });

  /// MDM names itself honestly. Claiming to be Chrome backfires: servers with
  /// bot protection see that the connection's TLS fingerprint isn't Chrome's
  /// and hang up or slow it to a crawl.
  static const String defaultUserAgent = 'Mozilla/5.0 (compatible; MDM/1.0)';

  final String userAgent;
  final Duration connectTimeout;

  /// Give up on a connection that sends nothing for this long.
  final Duration readTimeout;

  /// Failures allowed in a row per segment before the download fails.
  final int maxRetries;

  /// First retry delay; doubles each time, up to 30 s.
  final Duration retryDelay;

  /// Don't split a segment if either half would be smaller than this.
  final int minSegmentSize;

  /// How often progress is flushed to storage and published as a checkpoint.
  final Duration checkpointInterval;

  /// Most connections to one server, whatever a download asks for.
  final int? perServerLimit;

  /// Bytes per second across all downloads; 0 means unlimited.
  final int globalSpeedLimit;

  /// Free bytes in a folder, when the platform can tell (checked before starting).
  final Future<int?> Function(String dir)? freeSpace;
}

/// What to download and how.
class DownloadRequest {
  const DownloadRequest({
    required this.url,
    required this.dir,
    this.fileName,
    this.referrer,
    this.cookies,
    this.userAgent,
    this.headers = const {},
    this.maxConnections = 8,
    this.speedLimit = 0,
    this.overwrite = false,
    this.maxRequest,
  });

  final String url;
  final String dir;

  /// Use this name instead of the one the server suggests.
  final String? fileName;
  final String? referrer;

  /// Raw `Cookie` header value.
  final String? cookies;
  final String? userAgent;
  final Map<String, String> headers;
  final int maxConnections;

  /// Bytes per second for this download; 0 means unlimited.
  final int speedLimit;

  /// Replace an existing file with the same name instead of using "name (2).ext".
  final bool overwrite;

  /// Most bytes to ask for in one request. Null: the host's known limit, else none.
  final int? maxRequest;

  /// The per-request limit to use: the one asked for, else the host's.
  int? get requestLimit => (maxRequest != null && maxRequest! > 0) ? maxRequest : requestSizeLimit(url);
}

/// The most bytes to ask for in one request to [url], if its host needs a limit.
/// YouTube's video servers slow any request over ~10 MB to a crawl, which is why
/// yt-dlp asks them for 10 MiB at a time.
int? requestSizeLimit(String url) {
  final host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
  if (host == 'googlevideo.com' || host.endsWith('.googlevideo.com')) {
    return 10 << 20;
  }
  return null;
}

/// Everything needed to resume a download later.
class Checkpoint {
  const Checkpoint({
    required this.url,
    required this.finalUrl,
    required this.fileName,
    required this.dir,
    required this.size,
    required this.resumable,
    required this.segments,
    this.etag,
    this.lastModified,
    this.contentType,
  });

  factory Checkpoint.fromJson(Map<String, dynamic> j) => Checkpoint(
        url: j['url'] as String,
        finalUrl: j['finalUrl'] as String,
        fileName: j['fileName'] as String,
        dir: j['dir'] as String,
        size: j['size'] as int?,
        resumable: j['resumable'] as bool,
        etag: j['etag'] as String?,
        lastModified: j['lastModified'] as String?,
        contentType: j['contentType'] as String?,
        segments: [for (final s in j['segments'] as List<dynamic>) SegState.fromJson(s as List<dynamic>)],
      );

  final String url;
  final String finalUrl;
  final String fileName;
  final String dir;
  final int? size;
  final bool resumable;
  final String? etag;
  final String? lastModified;
  final String? contentType;
  final List<SegState> segments;

  String get partFilePath => partPath(dir, fileName);
  int get downloaded => segments.fold(0, (sum, s) => sum + (s.written - s.start));

  Map<String, dynamic> toJson() => {
        'url': url,
        'finalUrl': finalUrl,
        'fileName': fileName,
        'dir': dir,
        'size': size,
        'resumable': resumable,
        'etag': etag,
        'lastModified': lastModified,
        'contentType': contentType,
        'segments': [for (final s in segments) s.toJson()],
      };
}

/// What the server told us about the file.
class FileInfo {
  const FileInfo({
    required this.fileName,
    required this.dir,
    required this.size,
    required this.resumable,
    required this.finalUrl,
    this.contentType,
    this.etag,
    this.lastModified,
  });

  final String fileName;
  final String dir;
  final int? size;
  final bool resumable;
  final String finalUrl;
  final String? contentType;
  final String? etag;
  final String? lastModified;
}

/// One open connection, for the details view.
class ConnectionInfo {
  const ConnectionInfo({required this.start, required this.received, required this.end, required this.speed});

  final int start;
  final int received;
  final int? end;
  final double speed;
}

class DownloadProgress {
  const DownloadProgress({
    required this.downloaded,
    required this.size,
    required this.speed,
    required this.eta,
    required this.connections,
    required this.segments,
  });

  final int downloaded;
  final int? size;

  /// Bytes per second, smoothed.
  final double speed;
  final Duration? eta;
  final List<ConnectionInfo> connections;
  final List<SegState> segments;
}

sealed class DownloadEvent {
  const DownloadEvent();
}

class DownloadStarted extends DownloadEvent {
  const DownloadStarted(this.info);
  final FileInfo info;
}

class DownloadProgressed extends DownloadEvent {
  const DownloadProgressed(this.progress);
  final DownloadProgress progress;
}

/// Save this to resume after a crash.
class DownloadCheckpointed extends DownloadEvent {
  const DownloadCheckpointed(this.checkpoint);
  final Checkpoint checkpoint;
}

class DownloadRestarted extends DownloadEvent {
  const DownloadRestarted(this.reason);
  final String reason;
}

class DownloadLog extends DownloadEvent {
  const DownloadLog(this.message);
  final String message;
}

sealed class DownloadOutcome {
  const DownloadOutcome();
}

class DownloadCompleted extends DownloadOutcome {
  const DownloadCompleted(this.path, this.size);
  final String path;
  final int size;
}

class DownloadPaused extends DownloadOutcome {
  const DownloadPaused(this.checkpoint);

  /// Null when nothing was downloaded yet.
  final Checkpoint? checkpoint;
}

class DownloadCancelled extends DownloadOutcome {
  const DownloadCancelled();
}

class DownloadFailed extends DownloadOutcome {
  const DownloadFailed(this.error, this.checkpoint);
  final EngineError error;
  final Checkpoint? checkpoint;
}

/// Joins a folder and a file name.
String joinPath(String dir, String name) => '$dir${Platform.pathSeparator}$name';
