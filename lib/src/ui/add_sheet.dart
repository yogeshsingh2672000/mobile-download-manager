import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../data/categories.dart';
import '../engine/engine.dart';
import '../engine/names.dart';
import '../media/media_info.dart';
import '../media/quality.dart';
import '../platform/platform_bridge.dart';
import '../util/format.dart';
import 'browser_screen.dart';
import 'glass.dart';
import 'scope.dart';

/// Where a link was found in MDM's browser: the page, its cookies and title.
/// Protected videos only download with the page's Referer and cookies.
class LinkContext {
  const LinkContext({this.referrer, this.cookies, this.pageTitle, this.isStream = false});

  final String? referrer;
  final String? cookies;
  final String? pageTitle;

  /// The browser saw this is an HLS/DASH playlist (sites often name them .txt
  /// or .json), so it goes straight to yt-dlp instead of being saved as a file.
  final bool isStream;

  Map<String, String> get headers => {
        if (referrer != null && referrer!.isNotEmpty) 'Referer': referrer!,
        if (cookies != null && cookies!.isNotEmpty) 'Cookie': cookies!,
      };
}

/// Checks a link: a plain file shows its name and size; a web page shows the
/// video's quality menu. Then it starts the download.
Future<void> showAddSheet(BuildContext context, String url, {LinkContext? from}) =>
    showGlassSheet<void>(context, (_) => _AddSheet(url: url, from: from), blur: from == null);

/// Hosts that are always web pages with videos: skip asking the server and go
/// straight to yt-dlp.
bool isVideoSite(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  const sites = [
    'youtube.com', 'youtu.be', 'instagram.com', 'tiktok.com', 'x.com', 'twitter.com', //
    'facebook.com', 'fb.watch', 'vimeo.com', 'dailymotion.com', 'reddit.com', 'twitch.tv',
    'soundcloud.com', 'pinterest.com', 'linkedin.com', 'bilibili.com', 'threads.net',
  ];
  return sites.any((s) => host == s || host.endsWith('.$s'));
}

class _AddSheet extends StatefulWidget {
  const _AddSheet({required this.url, this.from});

  final String url;
  final LinkContext? from;

  @override
  State<_AddSheet> createState() => _AddSheetState();
}

class _AddSheetState extends State<_AddSheet> {
  final TextEditingController _name = TextEditingController();
  String _checkingText = 'Checking the link…';
  bool _checking = true;
  bool _starting = false;
  String? _error;

  /// Set when the site wants a login: the browser button offers it.
  String? _loginSite;
  FileInfo? _file;
  MediaInfo? _media;
  List<QualityChoice> _choices = const [];

  @override
  void initState() {
    super.initState();
    _check();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    setState(() {
      _checking = true;
      _error = null;
      _loginSite = null;
      _checkingText = 'Checking the link…';
    });
    await ManagerScope.read(context).whenReady;
    if (!mounted) {
      return;
    }
    final path = Uri.tryParse(widget.url)?.path.toLowerCase() ?? '';
    if (widget.from?.isStream == true || path.endsWith('.m3u8')) {
      return _findStream();
    }
    if (isVideoSite(widget.url) || path.endsWith('.mpd')) {
      return _findMedia();
    }
    final manager = ManagerScope.read(context);
    try {
      final info = await manager.engine.probe(DownloadRequest(
        url: widget.url,
        dir: '',
        referrer: widget.from?.referrer,
        cookies: widget.from?.cookies,
      ));
      if (!mounted) {
        return;
      }
      final type = (info.contentType ?? '').toLowerCase();
      final page = type.contains('text/html') || type.contains('mpegurl') || type.contains('dash+xml');
      if (!page) {
        setState(() {
          _file = info;
          _name.text = _betterName(info.fileName);
          _checking = false;
        });
        return;
      }
    } on EngineError {
      // The server refused a plain download; yt-dlp may still find something.
    }
    await _findMedia();
  }

  /// A name for a stream link without a page title. Playlists are mostly
  /// called master/index/playlist, so the folder above names the video better.
  static String _streamName(String url) {
    final uri = Uri.tryParse(url);
    final parts = [
      for (final s in uri?.pathSegments ?? const <String>[])
        if (s.isNotEmpty) s.replaceFirst(RegExp(r'\.[^.]+$'), ''),
    ];
    const generic = {'master', 'index', 'playlist', 'prog_index', 'manifest', 'chunklist', 'stream', 'video', 'hls', 'main'};
    while (parts.length > 1 && generic.contains(parts.last.toLowerCase())) {
      parts.removeLast();
    }
    return parts.lastOrNull ?? uri?.host ?? 'video';
  }

  /// A stream caught in the browser (or an .m3u8 link): MDM reads its
  /// qualities itself; anything that isn't plain HLS goes to yt-dlp.
  Future<void> _findStream() async {
    final manager = ManagerScope.read(context);
    setState(() => _checkingText = 'Reading the stream…');
    final pageTitle = widget.from?.pageTitle?.trim() ?? '';
    try {
      final found = await manager.findStream(
        widget.url,
        widget.from?.headers ?? const {},
        pageTitle.isNotEmpty ? pageTitle : _streamName(widget.url),
      );
      if (!mounted) {
        return;
      }
      if (found != null && found.$2.isNotEmpty) {
        setState(() {
          _media = found.$1;
          _choices = found.$2;
          _checking = false;
        });
        return;
      }
    } on MediaToolError catch (e) {
      if (mounted) {
        setState(() {
          _error = e.message;
          _checking = false;
        });
      }
      return;
    }
    await _findMedia();
  }

  Future<void> _findMedia() async {
    final manager = ManagerScope.read(context);
    setState(() => _checkingText = 'Finding the video…');
    try {
      var info = await manager.findMedia(widget.url, headers: widget.from?.headers ?? const {});
      if (!mounted) {
        return;
      }
      // A stream caught in the browser is named after its address ("x36xhzz");
      // the page's title says more.
      final pageTitle = widget.from?.pageTitle?.trim() ?? '';
      final addressName = Uri.tryParse(widget.url)?.pathSegments.where((s) => s.isNotEmpty).lastOrNull ?? '';
      if (pageTitle.isNotEmpty && (info.title == 'video' || addressName.startsWith(info.title))) {
        info = info.withTitle(pageTitle);
      }
      final choices = info.isLive
          ? const <QualityChoice>[]
          : qualityChoices(info, appleOnly: manager.platform.appleMediaOnly, mp3: manager.platform.canMakeMp3);
      setState(() {
        _media = info;
        _choices = choices;
        _checking = false;
        if (info.isLive) {
          _error = 'This is a live stream. Recording live streams is not supported yet.';
        } else if (choices.isEmpty) {
          _error = manager.platform.appleMediaOnly
              ? 'This video only comes in formats iPhone can\'t play (such as VP9 or Opus).'
              : 'MDM found the page but no video it can download.';
        }
      });
    } on MediaToolError catch (e) {
      if (mounted) {
        setState(() {
          _error = e.message;
          _loginSite = e is LoginNeededError ? e.site : null;
          _checking = false;
        });
      }
    }
  }

  Future<void> _startFile() async {
    final manager = ManagerScope.read(context);
    final navigator = Navigator.of(context);
    HapticFeedback.mediumImpact();
    await manager.ensurePermissions();
    final name = _name.text.trim();
    manager.add(
      url: widget.url,
      fileName: name.isEmpty ? null : name,
      size: _file?.size,
      referrer: widget.from?.referrer,
      cookies: widget.from?.cookies,
    );
    navigator.pop();
  }

  /// Files found in the browser often have names like "video.mp4"; the page's
  /// title says more.
  String _betterName(String serverName) {
    final title = widget.from?.pageTitle?.trim() ?? '';
    final (stem, ext) = splitExtension(serverName);
    final generic = stem.length < 4 ||
        RegExp(r'^(video|index|master|playlist|file|download|media|stream|play)$', caseSensitive: false)
            .hasMatch(stem);
    if (title.isEmpty || !generic) {
      return serverName;
    }
    return sanitizeFileName(ext == null ? title : '$title.$ext');
  }

  void _openInBrowser() {
    final navigator = Navigator.of(context);
    navigator.pop();
    navigator.push(MaterialPageRoute<void>(builder: (_) => BrowserScreen(initialUrl: widget.url)));
  }

  Future<void> _startMedia(QualityChoice choice) async {
    if (_starting) {
      return;
    }
    final manager = ManagerScope.read(context);
    final navigator = Navigator.of(context);
    HapticFeedback.mediumImpact();
    setState(() => _starting = true);
    await manager.ensurePermissions();
    manager.addMedia(_media!, choice, pageUrl: widget.url);
    navigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 14, 22, 22),
      child: AnimatedSize(
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('New download', style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(
              widget.url,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 18),
            if (_checking)
              _Checking(text: _checkingText)
            else ...[
              if (_media != null) _MediaHeader(info: _media!),
              if (_error != null)
                _Problem(
                  message: _error!,
                  onRetry: _check,
                  onBrowser: widget.from == null ? _openInBrowser : null,
                  loginSite: _loginSite,
                )
              else if (_file != null)
                ..._fileDetails(theme, _file!)
              else if (_starting)
                const _Checking(text: 'Starting…')
              else if (_choices.isNotEmpty)
                _QualityMenu(choices: _choices, onPick: _startMedia),
            ],
          ],
        ),
      ),
    );
  }

  List<Widget> _fileDetails(ThemeData theme, FileInfo info) {
    final style = categoryStyle(categoryOf(info.fileName));
    return [
      Row(
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              color: style.color.withValues(alpha: 0.18),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Icon(style.icon, color: style.color),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  info.size == null ? 'Size unknown' : formatBytes(info.size!),
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
                Text(
                  info.resumable ? 'Fast download · can pause and resume' : 'One connection · cannot resume',
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 16),
      TextField(
        controller: _name,
        decoration: const InputDecoration(labelText: 'File name', prefixIcon: Icon(Icons.edit_rounded)),
      ),
      const SizedBox(height: 18),
      FilledButton.icon(
        onPressed: _startFile,
        icon: const Icon(Icons.download_rounded),
        label: const Text('Start download'),
      ),
    ];
  }
}

class _MediaHeader extends StatelessWidget {
  const _MediaHeader({required this.info});

  final MediaInfo info;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final duration = info.duration;
    final meta = [
      if (info.site != null) info.site!,
      if (info.uploader != null) info.uploader!,
      if (duration != null) formatEta(Duration(seconds: duration.round())),
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: SizedBox(
              width: 128,
              height: 72,
              child: info.thumbnail == null
                  ? ColoredBox(
                      color: theme.colorScheme.primary.withValues(alpha: 0.15),
                      child: Icon(Icons.movie_rounded, color: theme.colorScheme.primary),
                    )
                  : Image.network(
                      info.thumbnail!,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => ColoredBox(
                        color: theme.colorScheme.primary.withValues(alpha: 0.15),
                        child: Icon(Icons.movie_rounded, color: theme.colorScheme.primary),
                      ),
                    ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  info.title,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
                if (meta.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    meta,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _QualityMenu extends StatelessWidget {
  const _QualityMenu({required this.choices, required this.onPick});

  final List<QualityChoice> choices;
  final ValueChanged<QualityChoice> onPick;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final video = choices.where((c) => !c.audioOnly).toList();
    final audio = choices.where((c) => c.audioOnly).toList();
    Widget grid(List<QualityChoice> list) => LayoutBuilder(
          builder: (context, constraints) {
            final width = (constraints.maxWidth - 10) / 2;
            return Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                for (final (i, c) in list.indexed)
                  SizedBox(
                    width: width,
                    child: _QualityTile(choice: c, highlight: i == 0, onTap: () => onPick(c)),
                  ),
              ],
            );
          },
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (video.isNotEmpty) ...[
          Text('Video', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          grid(video),
          const SizedBox(height: 16),
        ],
        if (audio.isNotEmpty) ...[
          Text('Sound only', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          grid(audio),
        ],
      ],
    );
  }
}

class _QualityTile extends StatelessWidget {
  const _QualityTile({required this.choice, required this.highlight, required this.onTap});

  final QualityChoice choice;
  final bool highlight;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = choice.audioOnly ? const Color(0xFFFF6CA8) : theme.colorScheme.primary;
    return GlassCard(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Row(
        children: [
          Icon(choice.audioOnly ? Icons.music_note_rounded : Icons.hd_rounded, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  choice.label,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: highlight ? color : null,
                  ),
                ),
                Text(
                  choice.detail,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Checking extends StatelessWidget {
  const _Checking({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 24),
      child: Column(
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 14),
          AnimatedSwitcher(duration: const Duration(milliseconds: 250), child: Text(text, key: ValueKey(text))),
        ],
      ),
    );
  }
}

class _Problem extends StatelessWidget {
  const _Problem({required this.message, required this.onRetry, this.onBrowser, this.loginSite});

  final String message;
  final VoidCallback onRetry;

  /// The site wants a login: the browser button opens it for that.
  final String? loginSite;

  /// Opens the page in MDM's browser, where the video can be caught while it plays.
  final VoidCallback? onBrowser;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.info_outline_rounded, color: theme.colorScheme.error),
            const SizedBox(width: 10),
            Expanded(child: Text(message)),
          ],
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(child: OutlinedButton(onPressed: onRetry, child: const Text('Try again'))),
            if (onBrowser != null) ...[
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton.icon(
                  onPressed: onBrowser,
                  icon: Icon(loginSite == null ? Icons.travel_explore_rounded : Icons.login_rounded),
                  label: Text(loginSite == null ? 'Open in browser' : 'Log in'),
                ),
              ),
            ],
          ],
        ),
        if (onBrowser != null) ...[
          const SizedBox(height: 8),
          Text(
            loginSite == null
                ? 'In the browser, play the video and MDM catches it.'
                : 'Opens the video\'s page in MDM\'s browser. Log in, then tap Find video.',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
        ],
      ],
    );
  }
}
