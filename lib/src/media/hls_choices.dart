import 'dart:io';

import '../engine/errors.dart';
import 'hls.dart';
import 'media_info.dart';
import 'quality.dart';

/// What a caught HLS stream offers, read by MDM itself (no yt-dlp): one entry
/// per quality, best first, with sizes worked out from bitrate and length.
Future<(MediaInfo, List<QualityChoice>)> inspectHls(
  String url,
  Map<String, String> headers, {
  required String title,
}) async {
  final client = HttpClient();
  try {
    final uri = Uri.parse(url);
    final playlist = await fetchHlsPlaylist(client, uri, headers);
    final choices = <QualityChoice>[];
    double? duration;
    if (playlist is HlsMaster) {
      final variants = [...playlist.variants]..sort((a, b) {
          final byHeight = (b.height ?? 0).compareTo(a.height ?? 0);
          return byHeight != 0 ? byHeight : b.bandwidth.compareTo(a.bandwidth);
        });
      if (variants.isEmpty) {
        throw const EngineError(EngineErrorKind.media, 'The stream lists no qualities.');
      }
      final best = await fetchHlsPlaylist(client, variants.first.uri, headers);
      if (best is HlsMedia) {
        if (best.drm) {
          throw const EngineError(EngineErrorKind.media, 'This stream is protected (DRM), so it cannot be downloaded.');
        }
        duration = best.duration;
      }
      final seen = <String>{};
      for (final v in variants) {
        final h = v.height;
        final label = h == null
            ? '${(v.bandwidth / 1000).round()} kbps'
            : h >= 2160
                ? '4K'
                : h >= 1440
                    ? '2K'
                    : '${h}p';
        if (!seen.add(label)) {
          continue;
        }
        final audio = playlist.audioFor(v);
        final bits = v.bandwidth + (audio == null ? 0 : 128000);
        choices.add(QualityChoice(
          label: label,
          container: 'mp4',
          hls: true,
          size: duration == null ? null : (bits / 8 * duration).round(),
          video: MediaFormat(
            formatId: 'hls-${v.bandwidth}',
            ext: 'ts',
            url: v.uri.toString(),
            protocol: 'hls',
            width: v.width,
            height: h,
            bitrate: v.bandwidth / 1000,
            vcodec: v.codecs,
            headers: headers,
          ),
          audio: audio == null
              ? null
              : MediaFormat(
                  formatId: 'hls-audio',
                  ext: 'ts',
                  url: audio.uri.toString(),
                  protocol: 'hls',
                  acodec: 'aac',
                  headers: headers,
                ),
        ));
      }
    } else if (playlist is HlsMedia) {
      if (playlist.drm) {
        throw const EngineError(EngineErrorKind.media, 'This stream is protected (DRM), so it cannot be downloaded.');
      }
      duration = playlist.duration;
      choices.add(QualityChoice(
        label: 'Best',
        container: 'mp4',
        hls: true,
        video: MediaFormat(formatId: 'hls', ext: 'ts', url: url, protocol: 'hls', headers: headers),
      ));
    }
    final info = MediaInfo(
      id: url,
      title: title,
      pageUrl: url,
      formats: [for (final c in choices) ...[c.video!, if (c.audio != null) c.audio!]],
      duration: duration,
      site: 'Stream',
      headers: headers,
    );
    return (info, choices);
  } finally {
    client.close(force: true);
  }
}
