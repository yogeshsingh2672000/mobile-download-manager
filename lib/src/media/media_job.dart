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
  });

  factory MediaPart.fromJson(Map<String, dynamic> j) => MediaPart(
        formatId: j['formatId'] as String,
        url: j['url'] as String,
        ext: j['ext'] as String,
        headers: (j['headers'] as Map<String, dynamic>? ?? const {}).cast<String, String>(),
        size: j['size'] as int?,
        done: j['done'] as bool? ?? false,
        path: j['path'] as String?,
        checkpoint: j['checkpoint'] == null ? null : Checkpoint.fromJson(j['checkpoint'] as Map<String, dynamic>),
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

  Map<String, dynamic> toJson() => {
        'formatId': formatId,
        'url': url,
        'ext': ext,
        'headers': headers,
        'size': size,
        'done': done,
        'path': path,
        'checkpoint': checkpoint?.toJson(),
      };
}
