import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// A local HTTP server that serves [data] like a real download server.
///
/// - `/file.bin`: supports ranges (206), with an ETag.
/// - `/norange.bin`: ignores ranges and always sends the whole file (200).
///
/// `?slow=1` sends each response in 32 KB pieces with a short pause, so several
/// connections get going and a download can be paused midway.
class TestServer {
  TestServer._(this._server, this.data);

  static Future<TestServer> start({int size = 6 * 1024 * 1024}) async {
    final data = Uint8List(size);
    var x = 12345;
    for (var i = 0; i < size; i++) {
      x = (x * 1103515245 + 12345) & 0x7FFFFFFF;
      data[i] = x >> 16;
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final s = TestServer._(server, data);
    server.listen(s._handle);
    return s;
  }

  final HttpServer _server;
  final Uint8List data;
  final Map<String, int> _open = {};
  final Map<String, int> _max = {};

  /// Most requests to [path] that were being answered at the same time.
  int maxConcurrent(String path) => _max[path] ?? 0;

  String url(String path) => 'http://127.0.0.1:${_server.port}$path';

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final open = _open[path] = (_open[path] ?? 0) + 1;
    if (open > (_max[path] ?? 0)) {
      _max[path] = open;
    }
    final res = req.response;
    try {
      final slow = req.uri.queryParameters['slow'] == '1';
      final ranges = req.uri.path == '/file.bin';
      if (req.uri.path != '/file.bin' && req.uri.path != '/norange.bin') {
        res.statusCode = 404;
        await res.close();
        return;
      }
      res.headers.contentType = ContentType('application', 'octet-stream');
      var start = 0;
      var end = data.length - 1;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (ranges) {
        res.headers
          ..set(HttpHeaders.acceptRangesHeader, 'bytes')
          ..set(HttpHeaders.etagHeader, '"v1"');
      }
      if (ranges && range != null) {
        final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range)!;
        start = int.parse(m.group(1)!);
        if (m.group(2)!.isNotEmpty) {
          end = int.parse(m.group(2)!).clamp(0, data.length - 1);
        }
        if (start >= data.length) {
          res.statusCode = 416;
          res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */${data.length}');
          await res.close();
          return;
        }
        res.statusCode = 206;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${data.length}');
      }
      res.contentLength = end - start + 1;
      const piece = 32 * 1024;
      for (var pos = start; pos <= end; pos += piece) {
        res.add(Uint8List.sublistView(data, pos, (pos + piece).clamp(0, end + 1)));
        if (slow) {
          await res.flush();
          await Future<void>.delayed(const Duration(milliseconds: 4));
        }
      }
      await res.close();
    } catch (_) {
      // The client hung up (pause, cancel, or a split segment finished).
    } finally {
      _open[path] = _open[path]! - 1;
    }
  }
}
