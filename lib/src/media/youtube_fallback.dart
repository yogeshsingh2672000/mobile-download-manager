import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'media_info.dart';

/// True for YouTube video addresses (watch pages, youtu.be, Shorts, music).
bool isYouTube(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return host == 'youtu.be' || host == 'youtube.com' || host.endsWith('.youtube.com');
}

/// Finds a YouTube video's streams without yt-dlp, with youtube_explode_dart.
///
/// This is how the iPhone gets YouTube (yt-dlp can't run there), and Android's
/// backup when yt-dlp fails. The streams are plain files MDM's own engine
/// downloads with several connections.
Future<MediaInfo> youtubeInfo(String url) async {
  final yt = YoutubeExplode();
  try {
    final video = await yt.videos.get(url);
    final manifest = await yt.videos.streamsClient.getManifest(video.id);
    final formats = <MediaFormat>[
      for (final s in manifest.muxed)
        _format(s, vcodec: s.videoCodec, acodec: s.audioCodec, width: s.videoResolution.width,
            height: s.videoResolution.height, fps: s.framerate.framesPerSecond.toDouble()),
      for (final s in manifest.videoOnly)
        _format(s, vcodec: s.videoCodec, acodec: 'none', width: s.videoResolution.width,
            height: s.videoResolution.height, fps: s.framerate.framesPerSecond.toDouble()),
      for (final s in manifest.audioOnly) _format(s, vcodec: 'none', acodec: s.audioCodec),
    ];
    return MediaInfo(
      id: video.id.value,
      title: video.title,
      pageUrl: 'https://www.youtube.com/watch?v=${video.id.value}',
      formats: formats.where((f) => f.usable).toList(),
      thumbnail: video.thumbnails.highResUrl,
      duration: video.duration?.inMilliseconds == null ? null : video.duration!.inMilliseconds / 1000,
      uploader: video.author,
      site: 'YouTube',
    );
  } finally {
    yt.close();
  }
}

MediaFormat _format(
  StreamInfo s, {
  required String vcodec,
  required String acodec,
  int? width,
  int? height,
  double? fps,
}) {
  final kbps = s.bitrate.kiloBitsPerSecond;
  return MediaFormat(
    formatId: '${s.tag}',
    ext: s.container.name.toLowerCase() == 'mp4' && vcodec == 'none' ? 'm4a' : s.container.name.toLowerCase(),
    url: s.url.toString(),
    protocol: 'https',
    width: width,
    height: height,
    fps: fps,
    vcodec: vcodec,
    acodec: acodec,
    bitrate: kbps,
    audioBitrate: vcodec == 'none' ? kbps : null,
    fileSize: s.size.totalBytes,
    note: s.qualityLabel,
  );
}
