import '../engine/engine.dart';
import '../media/media_job.dart';
import 'categories.dart';

enum DownloadStatus { queued, running, paused, completed, failed }

/// One entry in the download list. The saved fields survive restarts; the live
/// fields (speed, connections…) only exist while it downloads.
class DownloadItem {
  DownloadItem({
    required this.id,
    required this.url,
    required this.fileName,
    required this.dir,
    required this.createdAt,
    this.referrer,
    this.cookies,
    this.headers = const {},
    this.size,
    this.downloaded = 0,
    this.status = DownloadStatus.queued,
    this.error,
    this.completedAt,
    this.checkpoint,
    this.resumable = true,
    this.nameFromServer = true,
    this.media,
  });

  factory DownloadItem.fromJson(Map<String, dynamic> j) => DownloadItem(
        id: j['id'] as String,
        url: j['url'] as String,
        fileName: j['fileName'] as String,
        dir: j['dir'] as String,
        createdAt: DateTime.parse(j['createdAt'] as String),
        referrer: j['referrer'] as String?,
        cookies: j['cookies'] as String?,
        headers: (j['headers'] as Map<String, dynamic>? ?? const {}).cast<String, String>(),
        size: j['size'] as int?,
        downloaded: j['downloaded'] as int? ?? 0,
        status: DownloadStatus.values.byName(j['status'] as String),
        error: j['error'] as String?,
        completedAt: j['completedAt'] == null ? null : DateTime.parse(j['completedAt'] as String),
        checkpoint:
            j['checkpoint'] == null ? null : Checkpoint.fromJson(j['checkpoint'] as Map<String, dynamic>),
        resumable: j['resumable'] as bool? ?? true,
        nameFromServer: j['nameFromServer'] as bool? ?? true,
        media: j['media'] == null ? null : MediaJob.fromJson(j['media'] as Map<String, dynamic>),
      );

  final String id;
  final String url;
  final String? referrer;
  final String? cookies;
  final Map<String, String> headers;
  final DateTime createdAt;
  String fileName;
  String dir;
  int? size;
  int downloaded;
  DownloadStatus status;
  String? error;
  DateTime? completedAt;
  Checkpoint? checkpoint;
  bool resumable;

  /// True until the file name is settled (by the server, the user, or the video's title).
  bool nameFromServer;

  /// Set for a video found on a web page (null for a plain file).
  final MediaJob? media;

  // Live, not saved.
  double speed = 0;
  Duration? eta;
  List<ConnectionInfo> connections = const [];
  List<SegState> segments = const [];

  /// What is happening besides downloading, e.g. "Joining video and sound…".
  String? stage;

  String get path => joinPath(dir, fileName);
  FileCategory get category => categoryOf(fileName);

  /// 0–1, or null when the size is unknown.
  double? get fraction {
    if (status == DownloadStatus.completed) {
      return 1;
    }
    final s = size;
    return (s == null || s <= 0) ? null : (downloaded / s).clamp(0, 1).toDouble();
  }

  bool get isActive => status == DownloadStatus.running || status == DownloadStatus.queued;

  Map<String, dynamic> toJson() => {
        'id': id,
        'url': url,
        'fileName': fileName,
        'dir': dir,
        'createdAt': createdAt.toIso8601String(),
        'referrer': referrer,
        'cookies': cookies,
        'headers': headers,
        'size': size,
        'downloaded': downloaded,
        'status': status.name,
        'error': error,
        'completedAt': completedAt?.toIso8601String(),
        'checkpoint': checkpoint?.toJson(),
        'resumable': resumable,
        'nameFromServer': nameFromServer,
        'media': media?.toJson(),
      };
}
