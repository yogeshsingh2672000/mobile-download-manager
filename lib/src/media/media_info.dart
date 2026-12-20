import 'dart:convert';

/// What yt-dlp found on a page: the video's title and every available stream.
class MediaInfo {
  MediaInfo({
    required this.id,
    required this.title,
    required this.pageUrl,
    required this.formats,
    this.thumbnail,
    this.duration,
    this.uploader,
    this.site,
    this.isLive = false,
    this.headers = const {},
    this.login = false,
  });

  /// Parses `yt-dlp --dump-single-json` output.
  factory MediaInfo.fromYtdlpJson(String text) {
    final j = jsonDecode(text) as Map<String, dynamic>;
    final topHeaders = _headers(j['http_headers']);
    final formats = <MediaFormat>[
      for (final f in (j['formats'] as List<dynamic>? ?? const []))
        if (f is Map<String, dynamic>) MediaFormat.fromJson(f, topHeaders),
    ];
    // A page with one file has no format list, only the file itself.
    if (formats.isEmpty && j['url'] is String) {
      formats.add(MediaFormat.fromJson(j, topHeaders));
    }
    return MediaInfo(
      id: '${j['id'] ?? ''}',
      title: (j['title'] as String?)?.trim().isNotEmpty == true ? (j['title'] as String).trim() : 'video',
      pageUrl: (j['webpage_url'] ?? j['original_url'] ?? '') as String,
      formats: formats.where((f) => f.usable).toList(),
      thumbnail: _thumbnail(j),
      duration: (j['duration'] as num?)?.toDouble(),
      uploader: (j['uploader'] ?? j['channel']) as String?,
      site: (j['extractor_key'] ?? j['extractor']) as String?,
      isLive: j['is_live'] == true,
      headers: topHeaders,
    );
  }

  final String id;
  final String title;
  final String pageUrl;
  final List<MediaFormat> formats;

  /// The same video under a better title.
  MediaInfo withTitle(String newTitle) => _copy(title: newTitle);

  /// The same video, found with the site's login from MDM's browser.
  MediaInfo withLogin() => _copy(login: true);

  MediaInfo _copy({String? title, bool? login}) => MediaInfo(
        id: id,
        title: title ?? this.title,
        pageUrl: pageUrl,
        formats: formats,
        thumbnail: thumbnail,
        duration: duration,
        uploader: uploader,
        site: site,
        isLive: isLive,
        headers: headers,
        login: login ?? this.login,
      );
  final String? thumbnail;

  /// Seconds.
  final double? duration;
  final String? uploader;
  final String? site;
  final bool isLive;
  final Map<String, String> headers;

  /// Found with the site's login: downloading needs it too.
  final bool login;
}

/// One stream yt-dlp can get: video, audio, or both.
class MediaFormat {
  MediaFormat({
    required this.formatId,
    required this.ext,
    required this.url,
    required this.protocol,
    this.width,
    this.height,
    this.fps,
    this.vcodec,
    this.acodec,
    this.bitrate,
    this.audioBitrate,
    this.fileSize,
    this.note,
    this.headers = const {},
  });

  factory MediaFormat.fromJson(Map<String, dynamic> f, Map<String, String> fallbackHeaders) {
    var headers = _headers(f['http_headers']);
    if (headers.isEmpty) {
      headers = fallbackHeaders;
    }
    // Cookies the site set while yt-dlp looked (some video servers check them).
    final cookie = _cookieHeader(f['cookies']);
    if (cookie != null) {
      headers = {...headers, 'Cookie': cookie};
    }
    return MediaFormat(
      formatId: '${f['format_id'] ?? '0'}',
      ext: (f['ext'] as String? ?? 'mp4').toLowerCase(),
      url: f['url'] as String? ?? '',
      protocol: (f['protocol'] as String? ?? 'https').toLowerCase(),
      width: (f['width'] as num?)?.toInt(),
      height: (f['height'] as num?)?.toInt(),
      fps: (f['fps'] as num?)?.toDouble(),
      vcodec: f['vcodec'] as String?,
      acodec: f['acodec'] as String?,
      bitrate: (f['tbr'] as num?)?.toDouble(),
      audioBitrate: (f['abr'] as num?)?.toDouble(),
      fileSize: ((f['filesize'] ?? f['filesize_approx']) as num?)?.toInt(),
      note: f['format_note'] as String?,
      headers: headers,
    );
  }

  final String formatId;
  final String ext;
  final String url;
  final String protocol;
  final int? width;
  final int? height;
  final double? fps;
  final String? vcodec;
  final String? acodec;

  /// Total bitrate, kbit/s.
  final double? bitrate;

  /// Audio bitrate, kbit/s.
  final double? audioBitrate;
  final int? fileSize;
  final String? note;
  final Map<String, String> headers;

  static bool _none(String? codec) => codec == 'none';

  /// yt-dlp leaves both codecs empty for plain video files: treat those as video with sound.
  bool get _unknownCodecs => vcodec == null && acodec == null;

  bool get hasVideo => !_none(vcodec) && (vcodec != null || _unknownCodecs);
  bool get hasAudio => !_none(acodec) && (acodec != null || _unknownCodecs);

  /// A plain file MDM's own engine can fetch with several connections.
  bool get direct => protocol == 'https' || protocol == 'http';

  /// An HLS stream (its address is the stream's playlist).
  bool get isHls => protocol.startsWith('m3u8') || protocol == 'hls';

  /// Storyboards and other things that aren't real streams.
  bool get usable => url.isNotEmpty && protocol != 'mhtml' && ext != 'mhtml' && (hasVideo || hasAudio);

  /// Size in bytes, known or worked out from the bitrate.
  int? sizeFor(double? duration) {
    if (fileSize != null) {
      return fileSize;
    }
    final kbps = bitrate ?? audioBitrate;
    if (kbps == null || duration == null) {
      return null;
    }
    return (kbps * 1000 / 8 * duration).round();
  }
}

/// The page's picture. For YouTube, `hqdefault.jpg` always exists, while the
/// "best" picture yt-dlp names may not (old videos have no maxresdefault).
String? _thumbnail(Map<String, dynamic> j) {
  final site = '${j['extractor_key'] ?? j['extractor'] ?? ''}'.toLowerCase();
  final id = j['id'];
  if (site == 'youtube' && id is String && id.isNotEmpty) {
    return 'https://i.ytimg.com/vi/$id/hqdefault.jpg';
  }
  return j['thumbnail'] as String?;
}

/// yt-dlp lists a format's cookies Set-Cookie style ("a=1; Domain=.x.com;
/// Path=/; b=2; …"); a request wants only the name=value pairs.
String? _cookieHeader(Object? value) {
  if (value is! String || value.isEmpty) {
    return null;
  }
  const attributes = {'domain', 'path', 'expires', 'max-age', 'secure', 'httponly', 'samesite', 'version', 'comment'};
  final pairs = [
    for (final part in value.split(';'))
      if (part.contains('=') && !attributes.contains(part.split('=').first.trim().toLowerCase())) part.trim(),
  ];
  return pairs.isEmpty ? null : pairs.join('; ');
}

Map<String, String> _headers(Object? value) {
  if (value is! Map) {
    return const {};
  }
  return {for (final e in value.entries) '${e.key}': '${e.value}'};
}
