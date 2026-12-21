import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';

import '../data/handoff.dart';
import '../media/ts_mp4.dart';
import 'ios_ytdlp.dart';

/// MDM's link to its native Android and iOS code (one method channel).
///
/// Every call degrades gracefully where the native side is missing (tests,
/// desktop): it does nothing, or uses a plain folder under the temp directory.
class PlatformBridge {
  PlatformBridge({MethodChannel? channel, String? fallbackDir})
      : _channel = channel ?? const MethodChannel('mdm/platform'),
        _fallback = fallbackDir ?? Directory.systemTemp.path {
    _channel.setMethodCallHandler(_onCall);
  }

  final MethodChannel _channel;
  final String _fallback;
  final StreamController<String> _shared = StreamController<String>.broadcast();
  final StreamController<YtdlpProgress> _ytdlp = StreamController<YtdlpProgress>.broadcast();
  final StreamController<void> _handoffDone = StreamController<void>.broadcast();

  /// Text shared to MDM from another app while it is running.
  Stream<String> get sharedTexts => _shared.stream;

  /// Progress of downloads yt-dlp runs itself.
  Stream<YtdlpProgress> get ytdlpProgress => _ytdlp.stream;

  /// iPhone: every piece given to iOS's background downloader has finished.
  Stream<void> get handoffDone => _handoffDone.stream;

  Future<Object?> _onCall(MethodCall call) async {
    if (call.method == 'sharedText' && call.arguments is String) {
      _shared.add(call.arguments as String);
    } else if (call.method == 'ytdlpProgress' && call.arguments is Map) {
      final a = call.arguments as Map;
      _ytdlp.add(YtdlpProgress(
        id: '${a['id']}',
        percent: (a['percent'] as num?)?.toDouble() ?? 0,
        etaSeconds: (a['eta'] as num?)?.toInt() ?? 0,
        line: '${a['line'] ?? ''}',
      ));
    } else if (call.method == 'handoffDone') {
      _handoffDone.add(null);
    }
    return null;
  }

  /// Like [_invoke], but failures become a [MediaToolError] with yt-dlp's or FFmpeg's message.
  Future<T?> _invokeMedia<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      throw const MediaToolError('Finding videos on web pages is not available on this phone yet.');
    } on PlatformException catch (e) {
      throw MediaToolError(e.message ?? e.code);
    }
  }

  Future<IosYtdlp>? _iosYtdlp;

  /// yt-dlp inside MDM on iPhone (Python run by serious_python). One for the
  /// app, also when several callers ask at once (Python runs once per process).
  Future<IosYtdlp> _ios() =>
      _iosYtdlp ??= appDataDir().then((dir) => IosYtdlp('$dir${Platform.pathSeparator}python'));

  /// The end of yt-dlp's own log on iPhone (empty elsewhere), for finding problems.
  Future<String> ytdlpLog() async => Platform.isIOS ? (await _ios()).log() : '';

  /// iPhone self-check: solves YouTube puzzles of one player file with the
  /// phone's JavaScript engine ({player_url, n: [...], sig: [...]}).
  Future<Map<String, dynamic>> ytdlpSolve(Map<String, Object?> puzzles) async => (await _ios()).solve(puzzles);

  /// Starts what yt-dlp needs early (iPhone: Python), so the first link is quicker.
  Future<void> warmUpYtdlp() async {
    if (Platform.isIOS) {
      await (await _ios()).warmUp();
    }
  }

  /// Everything yt-dlp knows about a web page, as its JSON text.
  /// [cookies]: a cookies.txt file with the site's login (see writeSiteCookies).
  Future<String> extract(String url, {Map<String, String> headers = const {}, String? cookies}) async {
    if (Platform.isIOS) {
      return (await _ios()).extract(url, headers, cookies);
    }
    return (await _invokeMedia<String>('extract', {'url': url, 'headers': headers, 'cookies': cookies})) ?? '';
  }

  /// Lets yt-dlp download [format] of [url] into [output] (for streams made of many pieces).
  Future<void> ytdlpDownload({
    required String id,
    required String url,
    required String format,
    required String output,
    Map<String, String> headers = const {},
    String? cookies,
    String? merge,
  }) async {
    if (Platform.isIOS) {
      await _iosYtdlpDownload(id, url, format, output, headers, cookies);
      return;
    }
    await _invokeMedia<String>('ytdlpDownload', {
      'id': id,
      'url': url,
      'format': format,
      'output': output,
      'headers': headers,
      'cookies': cookies,
      'merge': merge,
    });
  }

  /// iPhone: yt-dlp can't join video and sound there (no FFmpeg), so each
  /// stream is downloaded on its own and AVFoundation joins them.
  Future<void> _iosYtdlpDownload(
    String id,
    String url,
    String format,
    String output,
    Map<String, String> headers,
    String? cookies,
  ) async {
    final ytdlp = await _ios();
    final formats = format.split('+');
    final paths = [for (var i = 0; i < formats.length; i++) formats.length == 1 ? output : '$output.part$i'];
    for (var i = 0; i < formats.length; i++) {
      await ytdlp.download(
        id: id,
        url: url,
        format: formats[i],
        output: paths[i],
        headers: headers,
        cookies: cookies,
        onProgress: _ytdlp.add,
      );
    }
    if (formats.length > 1) {
      await joinVideoAudio(paths[0], paths[1], output);
      for (final p in paths) {
        await _deleteQuietly(p);
      }
    }
  }

  /// Stops a download yt-dlp is running.
  Future<void> ytdlpCancel(String id) async {
    if (Platform.isIOS) {
      await (await _ios()).cancel(id);
      return;
    }
    await _invoke<bool>('ytdlpCancel', {'id': id});
  }

  /// Runs FFmpeg. Returns its exit code and the end of its output.
  Future<(int, String)> ffmpeg(List<String> args) async {
    final r = await _invokeMedia<Map<Object?, Object?>>('ffmpeg', {'args': args});
    return ((r?['code'] as int?) ?? -1, '${r?['log'] ?? ''}');
  }

  /// True where MDM can make MP3s (Android, with FFmpeg). iPhone keeps M4A.
  bool get canMakeMp3 => !Platform.isIOS;

  /// True where only Apple-friendly streams can be joined (MP4 video, M4A sound).
  bool get appleMediaOnly => Platform.isIOS;

  /// Joins a video stream and a sound stream into [output] without re-encoding:
  /// FFmpeg on Android; on iPhone MDM's own MPEG-TS converter and AVFoundation.
  Future<void> joinVideoAudio(String video, String audio, String output) async {
    if (!Platform.isIOS) {
      await _ffmpegOrThrow(['-y', '-i', video, '-i', audio, '-map', '0:v:0', '-map', '1:a:0', '-c', 'copy', output]);
      return;
    }
    final videoTs = await streamKind(video) != StreamKind.other;
    final audioTs = await streamKind(audio) != StreamKind.other;
    if (videoTs && audioTs) {
      await _tsToMp4([video, audio], output);
      return;
    }
    // One of them is already MP4 (fragmented HLS, DASH): AVFoundation joins,
    // after turning the other one into an MP4 if needed.
    final temps = <String>[];
    Future<String> asMp4(String path, bool ts) async {
      if (!ts) {
        return path;
      }
      final mp4 = '$path.mp4';
      await _tsToMp4([path], mp4);
      temps.add(mp4);
      return mp4;
    }
    try {
      await _invokeMedia<bool>('mux', {
        'video': await asMp4(video, videoTs),
        'audio': await asMp4(audio, audioTs),
        'output': output,
      });
    } finally {
      for (final t in temps) {
        await _deleteQuietly(t);
      }
    }
  }

  /// Rewrites a downloaded stream (MPEG-TS pieces, or MP4 kept in fragments)
  /// as a normal MP4, without re-encoding.
  Future<void> remux(String input, String output) async {
    if (!Platform.isIOS) {
      await _ffmpegOrThrow(['-y', '-i', input, '-c', 'copy', output]);
      return;
    }
    if (await streamKind(input) != StreamKind.other) {
      await _tsToMp4([input], output);
      return;
    }
    await _invokeMedia<bool>('remux', {'input': input, 'output': output});
  }

  /// MDM's own MPEG-TS to MP4 converter, away from the screen's thread.
  static Future<void> _tsToMp4(List<String> inputs, String output) async {
    try {
      await Isolate.run(() => tsToMp4(inputs, output));
    } on FormatException catch (e) {
      throw MediaToolError('Could not turn the stream into an MP4: ${e.message}');
    }
  }

  static Future<void> _deleteQuietly(String path) async {
    try {
      await File(path).delete();
    } on FileSystemException {
      // Already gone.
    }
  }

  /// Rewrites a sound-only stream (often stored in pieces) as a normal M4A.
  Future<void> tidyAudio(String input, String output) async {
    if (Platform.isIOS) {
      await _invokeMedia<bool>('remuxAudio', {'input': input, 'output': output});
      return;
    }
    await _ffmpegOrThrow(['-y', '-i', input, '-vn', '-c', 'copy', output]);
  }

  /// Converts sound to MP3 (Android only; see [canMakeMp3]).
  Future<void> toMp3(String input, String output) =>
      _ffmpegOrThrow(['-y', '-i', input, '-vn', '-c:a', 'libmp3lame', '-q:a', '2', output]);

  Future<void> _ffmpegOrThrow(List<String> args) async {
    final (code, output) = await ffmpeg(args);
    if (code != 0) {
      final last = output.trim().split('\n').where((l) => l.trim().isNotEmpty).lastOrNull ?? 'unknown error';
      throw MediaToolError('FFmpeg failed: $last');
    }
  }

  /// Updates yt-dlp; null when that failed.
  Future<String?> ytdlpUpdate() async {
    if (Platform.isIOS) {
      return (await _ios()).update();
    }
    try {
      return await _invokeMedia<String>('ytdlpUpdate');
    } on MediaToolError {
      return null;
    }
  }

  /// Where video and sound streams wait until they are joined.
  Future<String> partsDir() async =>
      await _invoke<String>('partsDir') ?? '$_fallback${Platform.pathSeparator}mdm_parts';

  Future<T?> _invoke<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Where finished downloads go: Download/MDM on Android, the app's Files
  /// folder on iPhone.
  Future<String> downloadDir() async =>
      await _invoke<String>('downloadDir') ?? '$_fallback${Platform.pathSeparator}MDM';

  /// Where MDM keeps its own data (the download list and settings).
  Future<String> appDataDir() async =>
      await _invoke<String>('appDataDir') ?? '$_fallback${Platform.pathSeparator}mdm_data';

  /// iPhone: gives [pieces] to iOS's background downloader, which goes on
  /// while MDM is suspended. Returns how many started.
  Future<int> handOff(List<HandoffPiece> pieces) async {
    if (!Platform.isIOS || pieces.isEmpty) {
      return 0;
    }
    try {
      return await _channel.invokeMethod<int>('handOff', {'pieces': [for (final p in pieces) p.toJson()]}) ?? 0;
    } on PlatformException {
      return 0;
    } on MissingPluginException {
      return 0;
    }
  }

  /// iPhone: stops the pieces still on their way and returns the finished ones.
  Future<List<HandoffPiece>> handBack() async {
    if (!Platform.isIOS) {
      return const [];
    }
    try {
      final list = await _channel.invokeMethod<List<dynamic>>('handBack') ?? const [];
      return [for (final m in list) if (m is Map) HandoffPiece.fromJson(m)];
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  /// AES-128-CBC decryption (no padding removed) by the phone's own crypto
  /// (Android's javax.crypto, Apple's CommonCrypto), which uses the
  /// processor's AES instructions. Null where there is none (tests): MDM then
  /// decrypts in Dart.
  Future<Uint8List?> aesDecrypt(Uint8List data, Uint8List key, Uint8List iv) async {
    if (!Platform.isAndroid && !Platform.isIOS) {
      return null;
    }
    return _invoke<Uint8List>('aesDecrypt', {'data': data, 'key': key, 'iv': iv});
  }

  /// Free bytes in [path], if the platform can tell.
  Future<int?> freeSpace(String path) => _invoke<int>('freeSpace', {'path': path});

  /// Text shared to MDM before it started (null when none).
  Future<String?> initialSharedText() => _invoke<String>('initialSharedText');

  /// Asks for permission to show notifications (Android 13+). True when allowed.
  Future<bool> requestNotifications() async => await _invoke<bool>('requestNotifications') ?? false;

  /// Asks for storage permission where Android still needs it (Android 9 and 10).
  /// True when MDM can save to the Download folder.
  Future<bool> requestStorage() async => await _invoke<bool>('requestStorage') ?? true;

  /// Keeps downloads running in the background, showing overall progress.
  /// [progress] is 0–100, or null when unknown.
  Future<void> showActive({required String title, required String text, int? progress}) =>
      _invoke<void>('serviceUpdate', {'title': title, 'text': text, 'progress': progress});

  /// No more active downloads: stop the background service.
  Future<void> hideActive() => _invoke<void>('serviceStop');

  /// Android: sends MDM to the background without closing its screen.
  Future<void> moveToBack() async {
    if (Platform.isAndroid) {
      await _invoke<bool>('moveToBack');
    }
  }

  /// A "download finished" or "download failed" notification.
  Future<void> notify({required int id, required String title, required String text}) =>
      _invoke<void>('notify', {'id': id, 'title': title, 'text': text});

  /// Makes a finished file show up in the gallery and file managers.
  Future<void> scanFile(String path) => _invoke<void>('scanFile', {'path': path});

  /// Opens a file in another app. False when no app can open it.
  Future<bool> openFile(String path, String mime) async =>
      await _invoke<bool>('openFile', {'path': path, 'mime': mime}) ?? false;

  /// Shows the system share sheet for a file.
  Future<void> shareFile(String path, String mime) => _invoke<void>('shareFile', {'path': path, 'mime': mime});

  /// Saves a video or picture to Photos (iPhone). True when saved.
  Future<bool> saveToPhotos(String path) async => await _invoke<bool>('saveToPhotos', {'path': path}) ?? false;
}

enum StreamKind { ts, packedAudio, other }

/// What a downloaded stream file holds: MPEG-TS, Apple's "packed audio"
/// (AAC with ID3 tags), or something else (MP4, WebM).
Future<StreamKind> streamKind(String path) async {
  try {
    final file = await File(path).open();
    try {
      final head = await file.read(189);
      if (head.length > 188 && head[0] == 0x47 && head[188] == 0x47) {
        return StreamKind.ts;
      }
      if (head.length >= 3 && head[0] == 0x49 && head[1] == 0x44 && head[2] == 0x33) {
        return StreamKind.packedAudio;
      }
      if (head.length >= 2 && head[0] == 0xff && (head[1] & 0xf6) == 0xf0) {
        return StreamKind.packedAudio;
      }
      return StreamKind.other;
    } finally {
      await file.close();
    }
  } on FileSystemException {
    return StreamKind.other;
  }
}

/// A yt-dlp or FFmpeg failure, with its message.
class MediaToolError implements Exception {
  const MediaToolError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The site only shows the video to logged-in users, and MDM's browser isn't
/// logged in there (yet).
class LoginNeededError extends MediaToolError {
  const LoginNeededError(super.message, this.site);

  final String site;
}

class YtdlpProgress {
  const YtdlpProgress({required this.id, required this.percent, required this.etaSeconds, required this.line});

  final String id;
  final double percent;
  final int etaSeconds;

  /// yt-dlp's progress line, e.g. "[download]  45.3% of ~50.12MiB at 2.31MiB/s ETA 00:21".
  final String line;
}
