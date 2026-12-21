import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:serious_python_darwin/serious_python_darwin.dart';

import 'platform_bridge.dart';

/// yt-dlp inside MDM on iPhone.
///
/// iPhone apps can't start other programs, so Python runs inside MDM
/// (serious_python) with python/main.py: a small web server on 127.0.0.1.
/// This class starts it once and talks to it. Every request carries a token
/// made up at start, so no other app can use the server.
class IosYtdlp {
  IosYtdlp(this._dataDir);

  /// Writable folder for Python (yt-dlp's cache, updates, the port file, a log).
  final String _dataDir;
  final HttpClient _http = HttpClient();

  /// Resolves to the token. Shared by every instance: Python can only run
  /// once in an app, and a second start ends the app.
  static Future<String>? _starting;

  File get _portFile => File('$_dataDir${Platform.pathSeparator}port');

  Future<String> _token() {
    final starting = _starting ??= _start();
    return starting.catchError((Object e) {
      _starting = null; // let the next call try again
      throw e;
    });
  }

  Future<String> _start() async {
    await Directory(_dataDir).create(recursive: true);
    if (_portFile.existsSync()) {
      _portFile.deleteSync();
    }
    final random = Random.secure();
    final token = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final python = SeriousPythonDarwin();
    final app = await python.prepareApp();
    final error = await python.run(
      '$app/main.py',
      environmentVariables: {'MDM_DATA': _dataDir, 'MDM_TOKEN': token},
    );
    if (error != null) {
      throw MediaToolError('yt-dlp could not start ($error).');
    }
    for (var i = 0; i < 300; i++) {
      if (_port() != null) {
        return token;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw const MediaToolError('yt-dlp did not start in time.');
  }

  int? _port() {
    try {
      return int.tryParse(_portFile.readAsStringSync().trim());
    } on FileSystemException {
      return null;
    }
  }

  /// Sends a request, waiting for the server to come back when iOS took its
  /// socket away (it restarts on a new port within a second or two).
  Future<HttpClientResponse> _send(String method, String path, [Map<String, Object?>? body]) async {
    final token = await _token();
    for (var attempt = 0;; attempt++) {
      final port = _port();
      try {
        if (port == null) {
          throw const SocketException('no port yet');
        }
        final request = await _http.open(method, '127.0.0.1', port, path);
        // Python's server reads only bodies with a stated length (not chunked
        // ones) and may have restarted, so no connection is kept for reuse.
        final bytes = body == null ? const <int>[] : utf8.encode(jsonEncode(body));
        request
          ..persistentConnection = false
          ..contentLength = bytes.length;
        request.headers
          ..set('X-MDM-Token', token)
          ..contentType = ContentType.json;
        request.add(bytes);
        return await request.close();
      } on SocketException {
        if (attempt >= 30) {
          throw const MediaToolError('yt-dlp stopped answering. Close MDM and open it again.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
    }
  }

  static Future<Map<String, dynamic>> _json(HttpClientResponse r) async {
    final text = await r.transform(utf8.decoder).join();
    final data = jsonDecode(text);
    if (r.statusCode != 200) {
      final error = data is Map ? '${data['error']}' : text;
      throw MediaToolError(error);
    }
    return data is Map<String, dynamic> ? data : {'value': data};
  }

  /// Starts Python early, so the first link doesn't wait for it.
  Future<void> warmUp() async {
    try {
      await _token();
    } on MediaToolError {
      // Reported when a link is looked up.
    }
  }

  /// Everything yt-dlp knows about a page, as its JSON text.
  Future<String> extract(String url, Map<String, String> headers, String? cookies) async {
    final r = await _send('POST', '/extract', {'url': url, 'headers': headers, 'cookies': cookies});
    if (r.statusCode == 200) {
      return r.transform(utf8.decoder).join();
    }
    await _json(r);
    return '';
  }

  /// Lets yt-dlp download one format; [onProgress] gets its progress.
  Future<void> download({
    required String id,
    required String url,
    required String format,
    required String output,
    required Map<String, String> headers,
    required String? cookies,
    required void Function(YtdlpProgress progress) onProgress,
  }) async {
    final r = await _send('POST', '/download', {
      'id': id,
      'url': url,
      'format': format,
      'output': output,
      'headers': headers,
      'cookies': cookies,
    });
    if (r.statusCode != 200) {
      await _json(r);
      return;
    }
    await for (final line in r.transform(utf8.decoder).transform(const LineSplitter())) {
      if (line.trim().isEmpty) {
        continue;
      }
      final m = jsonDecode(line) as Map<String, dynamic>;
      if (m['done'] == true) {
        return;
      }
      if (m['error'] != null) {
        throw MediaToolError('${m['error']}');
      }
      onProgress(YtdlpProgress(
        id: id,
        percent: (m['percent'] as num?)?.toDouble() ?? 0,
        etaSeconds: (m['eta'] as num?)?.toInt() ?? 0,
        line: '${m['line'] ?? ''}',
      ));
    }
    throw const MediaToolError('yt-dlp stopped before the download finished.');
  }

  Future<void> cancel(String id) async {
    try {
      await _json(await _send('POST', '/cancel', {'id': id}));
    } on MediaToolError {
      // Nothing running.
    }
  }

  /// DONE, ALREADY_UP_TO_DATE, or null when the update failed.
  Future<String?> update() async {
    try {
      return '${(await _json(await _send('POST', '/update', {})))['status']}';
    } on Object {
      return null;
    }
  }

  /// Solves YouTube puzzles with JavaScriptCore (a self-check; see python/main.py).
  Future<Map<String, dynamic>> solve(Map<String, Object?> puzzles) async =>
      _json(await _send('POST', '/solve', puzzles));

  /// The end of Python's log, for finding problems.
  Future<String> log() async {
    try {
      return '${(await _json(await _send('GET', '/log')))['log']}';
    } on Object catch (e) {
      return 'No log: $e';
    }
  }
}
