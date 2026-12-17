import 'dart:io';

import 'download_task.dart';
import 'errors.dart';
import 'http_session.dart';
import 'limiter.dart';
import 'models.dart';
import 'names.dart';

export 'download_task.dart' show DownloadTask;
export 'errors.dart';
export 'models.dart';
export 'segments.dart' show SegState;

/// MDM's download engine: segmented, resumable HTTP(S) downloads.
///
/// ```dart
/// final engine = DownloadEngine();
/// final task = engine.start(DownloadRequest(url: 'https://example.com/file.zip', dir: dir));
/// task.events.listen(print);
/// final outcome = await task.done;
/// ```
class DownloadEngine implements DownloadEngineCore {
  DownloadEngine({this.config = const EngineConfig(), HttpClient? client})
      : globalLimiter = RateLimiter(config.globalSpeedLimit),
        client = client ?? _buildClient(config);

  @override
  final EngineConfig config;

  @override
  final HttpClient client;

  @override
  final RateLimiter globalLimiter;

  static HttpClient _buildClient(EngineConfig config) => HttpClient()
    ..connectionTimeout = config.connectTimeout
    ..idleTimeout = const Duration(seconds: 15)
    ..autoUncompress = false
    ..userAgent = config.userAgent;

  /// Bytes per second across all downloads; 0 means unlimited.
  int get globalSpeedLimit => globalLimiter.rate;
  set globalSpeedLimit(int bytesPerSecond) => globalLimiter.rate = bytesPerSecond;

  /// Starts (or, with a [resume] checkpoint, continues) a download.
  DownloadTask start(DownloadRequest request, {Checkpoint? resume}) => DownloadTask(this, request, resume);

  /// Asks the server about a download without saving anything: its name, size
  /// and whether it can resume.
  Future<FileInfo> probe(DownloadRequest request) async {
    final http = HttpSession(
      client: client,
      url: HttpSession.parseUrl(request.url),
      userAgent: request.userAgent ?? config.userAgent,
      readTimeout: config.readTimeout,
      maxRequest: request.requestLimit,
      headers: request.headers,
      referrer: request.referrer,
      cookies: request.cookies,
    );
    var result = await http.get(rangeStart: 0);
    if (result.status == 416) {
      await HttpSession.discard(result.response);
      result = await http.get();
    }
    final meta = ResponseMeta.from(result);
    await HttpSession.discard(result.response);
    if (meta.status < 200 || meta.status >= 300) {
      throw EngineError.http(meta.status);
    }
    final name = request.fileName != null
        ? sanitizeFileName(request.fileName!)
        : resolveFileName(
            contentDisposition: meta.contentDisposition,
            finalUrl: meta.finalUrl,
            originalUrl: http.url,
            contentType: meta.contentType,
          );
    return FileInfo(
      fileName: name,
      dir: request.dir,
      size: meta.totalSize,
      resumable: meta.status == 206,
      finalUrl: meta.finalUrl.toString(),
      contentType: meta.contentType,
      etag: meta.etag,
      lastModified: meta.lastModified,
    );
  }

  /// Closes all connections. Running downloads fail with a network error.
  void close() => client.close(force: true);
}
