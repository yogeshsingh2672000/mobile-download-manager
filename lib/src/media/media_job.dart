import '../engine/engine.dart';

/// How to get a video from a page: the streams to download and how to finish them.
class MediaJob {
  MediaJob({
    required this.pageUrl,
    required this.title,
    required this.container,
    required this.formatSelector,
    required this.viaYtdlp,
    required this.parts,
    this.thumbnail,
    this.toMp3 = false,
    this.viaHls = false,
    this.login = false,
    this.headers = const {},
  });

  factory MediaJob.fromJson(Map<String, dynamic> j) => MediaJob(
        pageUrl: j['pageUrl'] as String,
        title: j['title'] as String,
        container: j['container'] as String,
        formatSelector: j['formatSelector'] as String,
        viaYtdlp: j['viaYtdlp'] as bool? ?? false,
        thumbnail: j['thumbnail'] as String?,
        toMp3: j['toMp3'] as bool? ?? false,
        viaHls: j['viaHls'] as bool? ?? false,
        login: j['login'] as bool? ?? false,
        headers: (j['headers'] as Map<String, dynamic>? ?? const {}).cast<String, String>(),
        parts: [for (final p in j['parts'] as List<dynamic>? ?? const []) MediaPart.fromJson(p as Map<String, dynamic>)],
      );

  final String pageUrl;
  final String title;
  final String? thumbnail;

  /// File type of the result: mp4, webm, mkv, m4a, mp3.
  final String container;
  final bool toMp3;

  /// yt-dlp's format selector, e.g. "137+140".
  final String formatSelector;

  /// True when yt-dlp downloads it (streams made of many small pieces).
  final bool viaYtdlp;

  /// True when MDM's own HLS downloader fetches it (streams caught in the browser).
  final bool viaHls;

  /// The site wants its login from MDM's browser (see writeSiteCookies).
  final bool login;
  final Map<String, String> headers;

  /// Streams MDM's engine downloads one after the other (video, then sound).
  final List<MediaPart> parts;

  Map<String, dynamic> toJson() => {
        'pageUrl': pageUrl,
        'title': title,
        'thumbnail': thumbnail,
        'container': container,
        'toMp3': toMp3,
        'formatSelector': formatSelector,
        'viaYtdlp': viaYtdlp,
        'viaHls': viaHls,
        'login': login,
        'headers': headers,
        'parts': [for (final p in parts) p.toJson()],
      };
}

/// One stream of a [MediaJob].
class MediaPart {
  MediaPart({
    required this.formatId,
    required this.url,
    required this.ext,
    this.headers = const {},
    this.size,
    this.done = false,
    this.path,
    this.checkpoint,
    this.segmentsDone = 0,
    this.bytesDone = 0,
    Map<int, String>? prefetched,
  }) : prefetched = prefetched ?? {};

  factory MediaPart.fromJson(Map<String, dynamic> j) => MediaPart(
        formatId: j['formatId'] as String,
        url: j['url'] as String,
        ext: j['ext'] as String,
        headers: (j['headers'] as Map<String, dynamic>? ?? const {}).cast<String, String>(),
        size: j['size'] as int?,
        done: j['done'] as bool? ?? false,
        path: j['path'] as String?,
        checkpoint: j['checkpoint'] == null ? null : Checkpoint.fromJson(j['checkpoint'] as Map<String, dynamic>),
        segmentsDone: j['segmentsDone'] as int? ?? 0,
        bytesDone: j['bytesDone'] as int? ?? 0,
        prefetched: {
          for (final e in (j['prefetched'] as Map<String, dynamic>? ?? const {}).entries) int.parse(e.key): e.value as String,
        },
      );

  final String formatId;

  /// Stream addresses expire; MDM asks yt-dlp for fresh ones when that happens.
  String url;
  Map<String, String> headers;
  final String ext;
  int? size;
  bool done;

  /// Where the finished stream is, until it is joined.
  String? path;
  Checkpoint? checkpoint;

  /// HLS progress: pieces written, and the file's size after them (to resume).
  int segmentsDone;
  int bytesDone;

  /// iPhone: HLS pieces iOS fetched while MDM was away (piece number → file).
  final Map<int, String> prefetched;

  /// The partial file MDM's engine downloads this stream into (in the parts folder).
  String fileNameFor(String itemId) => '$itemId.$formatId.$ext'.replaceAll(RegExp(r'[^\w.\-]'), '_');

  Map<String, dynamic> toJson() => {
        'formatId': formatId,
        'url': url,
        'ext': ext,
        'headers': headers,
        'size': size,
        'done': done,
        'path': path,
        'checkpoint': checkpoint?.toJson(),
        'segmentsDone': segmentsDone,
        'bytesDone': bytesDone,
        'prefetched': {for (final e in prefetched.entries) '${e.key}': e.value},
      };
}
