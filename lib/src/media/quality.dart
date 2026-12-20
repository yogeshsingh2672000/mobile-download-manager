import '../util/format.dart';
import 'media_info.dart';

/// One entry of the quality menu.
class QualityChoice {
  const QualityChoice({
    required this.label,
    required this.container,
    this.video,
    this.audio,
    this.toMp3 = false,
    this.size,
    this.fps,
    this.hls = false,
  });

  /// "1080p", "4K", "Audio".
  final String label;

  /// File type of the result: mp4, webm, mkv, m4a, mp3.
  final String container;

  /// The video stream; it may carry the sound too.
  final MediaFormat? video;

  /// A separate sound stream, joined with the video after downloading.
  final MediaFormat? audio;
  final bool toMp3;

  /// Estimated bytes.
  final int? size;
  final double? fps;

  /// A caught HLS stream MDM downloads itself (with repair of disguised pieces).
  final bool hls;

  bool get audioOnly => video == null;

  /// True when yt-dlp must fetch it (streams made of many small pieces).
  bool get viaYtdlp => !hls && ((video != null && !video!.direct) || (audio != null && !audio!.direct));

  /// yt-dlp's format selector, e.g. "137+140".
  String get formatSelector => [video?.formatId, audio?.formatId].whereType<String>().join('+');

  /// "MP4 · 60 fps · 123 MB".
  String get detail => [
        toMp3 ? 'MP3' : container.toUpperCase(),
        if (fps != null && fps! > 31) '${fps!.round()} fps',
        if (size != null) '~${formatBytes(size!)}',
      ].join(' · ');
}

/// The quality menu for [info]: one entry per video resolution (best first),
/// then sound-only entries.
///
/// [appleOnly] (iPhone) keeps what the iPhone can join and save: H.264/HEVC
/// video and AAC sound, and no MP3 (there is no encoder). There, HLS streams
/// go to MDM's own stream downloader, so they get a [QualityChoice.hls].
List<QualityChoice> qualityChoices(MediaInfo info, {bool appleOnly = false, bool mp3 = true}) {
  final duration = info.duration;
  final usable = appleOnly ? info.formats.where(_appleFriendly).toList() : info.formats;
  // iPhone: video and sound both HLS → MDM's stream downloader (it repairs
  // disguised pieces and is faster). Sites that need a login stay with
  // yt-dlp, which sends the login cookies.
  bool ownHls(MediaFormat v, MediaFormat? a) => appleOnly && !info.login && v.isHls && (a == null || a.isHls);
  final videos = usable.where((f) => f.hasVideo).toList();
  final audios = usable.where((f) => f.hasAudio && !f.hasVideo).toList();

  MediaFormat? bestAudio({required bool forMp4, bool hls = false}) {
    var matching = audios.where((a) => forMp4 ? _isMp4Audio(a) : a.ext == 'webm').toList();
    if (hls) {
      // HLS video plays with HLS sound when the site has it.
      final sameKind = matching.where((a) => a.isHls).toList();
      matching = sameKind.isNotEmpty ? sameKind : matching;
    }
    final pool = matching.isNotEmpty ? matching : audios;
    if (pool.isEmpty) {
      return null;
    }
    pool.sort((a, b) => _audioScore(b).compareTo(_audioScore(a)));
    return pool.first;
  }

  final choices = <QualityChoice>[];
  final byHeight = <int, List<MediaFormat>>{};
  final noHeight = <MediaFormat>[];
  for (final v in videos) {
    if (v.height == null) {
      noHeight.add(v);
    } else {
      byHeight.putIfAbsent(v.height!, () => []).add(v);
    }
  }
  final heights = byHeight.keys.toList()..sort((a, b) => b.compareTo(a));
  final groups = [for (final h in heights) byHeight[h]!, if (heights.isEmpty && noHeight.isNotEmpty) noHeight];

  for (final group in groups) {
    group.sort((a, b) => _videoScore(b).compareTo(_videoScore(a)));
    final v = group.first;
    if (v.hasAudio) {
      choices.add(QualityChoice(
        label: _label(v.height),
        container: appleOnly ? 'mp4' : v.ext,
        video: v,
        size: v.sizeFor(duration),
        fps: v.fps,
        hls: ownHls(v, null),
      ));
      continue;
    }
    final mp4Video = v.ext == 'mp4' || (v.vcodec ?? '').startsWith('avc') || (v.vcodec ?? '').startsWith('av01');
    final a = bestAudio(forMp4: mp4Video, hls: appleOnly && v.isHls);
    final container = a == null
        ? v.ext
        : mp4Video && _isMp4Audio(a)
            ? 'mp4'
            : (v.ext == 'webm' && a.ext == 'webm')
                ? 'webm'
                : 'mkv';
    final vSize = v.sizeFor(duration);
    final aSize = a?.sizeFor(duration);
    choices.add(QualityChoice(
      label: _label(v.height),
      container: container,
      video: v,
      audio: a,
      size: vSize == null ? null : vSize + (aSize ?? 0),
      fps: v.fps,
      hls: ownHls(v, a),
    ));
  }

  final m4a = bestAudio(forMp4: true);
  if (m4a != null) {
    final mp4Like = _isMp4Audio(m4a);
    choices.add(QualityChoice(
      label: 'Audio',
      container: mp4Like ? 'm4a' : m4a.ext,
      audio: m4a,
      size: m4a.sizeFor(duration),
      hls: appleOnly && !info.login && m4a.isHls,
    ));
    if (mp3 && !appleOnly) {
      choices.add(QualityChoice(label: 'Audio', container: 'mp3', audio: m4a, toMp3: true, size: m4a.sizeFor(duration)));
    }
  }
  return choices;
}

bool _appleFriendly(MediaFormat f) {
  // Plain files (MDM's engine), HLS (MDM's stream downloader) and DASH
  // pieces (yt-dlp inside MDM).
  if (!f.direct && !f.isHls && f.protocol != 'http_dash_segments') {
    return false;
  }
  final v = (f.vcodec ?? '').toLowerCase();
  final a = (f.acodec ?? '').toLowerCase();
  final videoOk = !f.hasVideo || v.startsWith('avc') || v.startsWith('hvc') || v.startsWith('hev') || (v.isEmpty && f.ext == 'mp4');
  final audioOk = !f.hasAudio || a.startsWith('mp4a') || (a.isEmpty && (f.ext == 'm4a' || f.ext == 'mp4'));
  return videoOk && audioOk;
}

String _label(int? height) {
  if (height == null) {
    return 'Best';
  }
  if (height >= 2160) {
    return '4K';
  }
  if (height >= 1440) {
    return '2K';
  }
  return '${height}p';
}

bool _isMp4Audio(MediaFormat a) => a.ext == 'm4a' || a.ext == 'mp4' || (a.acodec ?? '').startsWith('mp4a');

/// Higher is better: plain files first (fast and resumable), then codecs every
/// phone plays, then frame rate and bitrate.
double _videoScore(MediaFormat v) {
  final codec = (v.vcodec ?? '').toLowerCase();
  final codecScore = codec.startsWith('avc')
      ? 3
      : (codec.startsWith('vp9') || codec.startsWith('vp09'))
          ? 2
          : codec.startsWith('av01')
              ? 1
              : 2;
  return (v.direct ? 1e9 : 0) + codecScore * 1e7 + (v.fps ?? 30) * 1e4 + (v.bitrate ?? 0);
}

double _audioScore(MediaFormat a) => (a.direct ? 1e9 : 0) + (a.audioBitrate ?? a.bitrate ?? 0);
