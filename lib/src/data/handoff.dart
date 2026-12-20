import 'dart:math' as math;

import '../engine/engine.dart';
import '../engine/segments.dart' show openEnd;

/// iPhone: one piece of a download handed to iOS's background downloader
/// while MDM is away from the screen (iOS suspends MDM's own connections).
class HandoffPiece {
  const HandoffPiece({
    required this.job,
    required this.index,
    required this.url,
    required this.headers,
    required this.path,
    this.from,
    this.to,
    this.write = false,
    this.create = false,
  });

  factory HandoffPiece.fromJson(Map<dynamic, dynamic> j) => HandoffPiece(
        job: '${j['job']}',
        index: (j['index'] as num).toInt(),
        url: '${j['url']}',
        headers: {for (final e in (j['headers'] as Map? ?? const {}).entries) '${e.key}': '${e.value}'},
        path: '${j['path']}',
        from: (j['from'] as num?)?.toInt(),
        to: (j['to'] as num?)?.toInt(),
        write: j['write'] == true,
        create: j['create'] == true,
      );

  /// The download's id, or "id#part" for one stream of a video.
  final String job;
  final int index;
  final String url;
  final Map<String, String> headers;

  /// [write]: the partial file the bytes go into, at [from]. Otherwise the
  /// file the piece is saved as (an HLS piece).
  final String path;

  /// Bytes [from, to) of the file; null: the whole answer.
  final int? from;
  final int? to;
  final bool write;

  /// May create [path] when it isn't there yet (a stream not started).
  final bool create;

  Map<String, Object?> toJson() => {
        'job': job,
        'index': index,
        'url': url,
        'headers': headers,
        'path': path,
        'from': from,
        'to': to,
        'write': write,
        'create': create,
      };
}

/// Background requests are kept small: a piece that is cut off is lost
/// whole, and YouTube slows requests over 10 MB down.
const int handoffChunk = 8 << 20;

/// The bytes [segments] still need, in ranges of at most [chunk] bytes.
List<(int, int)> unfinishedRanges(List<SegState> segments, {int chunk = handoffChunk}) => [
      for (final s in segments)
        if (s.end != openEnd)
          for (var a = s.written; a < s.end; a += chunk) (a, math.min(a + chunk, s.end)),
    ];

/// [segments] with [ranges] (finished in the background) marked as on disk.
/// A segment with holes is split, so each part is "written up to here".
List<SegState> markWritten(List<SegState> segments, List<(int, int)> ranges) {
  final out = <SegState>[];
  for (final s in segments) {
    final have = <(int, int)>[
      if (s.written > s.start) (s.start, s.written),
      for (final r in ranges)
        if (math.max(r.$1, s.start) < math.min(r.$2, s.end)) (math.max(r.$1, s.start), math.min(r.$2, s.end)),
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    var start = s.start;
    var written = s.start;
    for (final (a, b) in have) {
      if (a <= written) {
        written = math.max(written, b);
      } else {
        out.add(SegState(start, written, a));
        start = a;
        written = b;
      }
    }
    out.add(SegState(start, written, s.end));
  }
  return out;
}

/// [cp] with [ranges] marked as on disk.
Checkpoint checkpointWith(Checkpoint cp, List<(int, int)> ranges) => Checkpoint(
      url: cp.url,
      finalUrl: cp.finalUrl,
      fileName: cp.fileName,
      dir: cp.dir,
      size: cp.size,
      resumable: cp.resumable,
      etag: cp.etag,
      lastModified: cp.lastModified,
      contentType: cp.contentType,
      segments: markWritten(cp.segments, ranges),
    );
