import 'dart:collection';

import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:material_ui/material_ui.dart';

import '../browser/site.dart';
import '../browser/sniffer_js.dart';
import 'add_sheet.dart';
import 'glass.dart';

/// MDM's browser: open any site, play the video, and MDM catches its stream,
/// like the CDM browser extension does on a PC.
class BrowserScreen extends StatefulWidget {
  const BrowserScreen({super.key, this.initialUrl});

  final String? initialUrl;

  @override
  State<BrowserScreen> createState() => _BrowserScreenState();
}

/// A video or sound the page loaded.
class _Found {
  _Found({required this.url, required this.type, required this.page, required this.title, this.allQualities = false});

  final String url;
  final String type;
  final String page;
  final String title;

  /// A main HLS playlist: it offers every quality of the video.
  bool allQualities;

  String get kind {
    final u = url.toLowerCase();
    if (type.contains('mpegurl') || u.contains('.m3u8')) {
      return 'Stream (HLS)';
    }
    if (type.contains('dash') || u.contains('.mpd')) {
      return 'Stream (DASH)';
    }
    if (type.startsWith('audio/') || RegExp(r'\.(mp3|m4a|aac|ogg|opus|wav|flac)(\?|$)').hasMatch(u)) {
      return 'Sound file';
    }
    return 'Video file';
  }

  IconData get icon => switch (kind) {
        'Sound file' => Icons.music_note_rounded,
        'Video file' => Icons.movie_rounded,
        _ => Icons.stream_rounded,
      };
}

class _BrowserScreenState extends State<BrowserScreen> {
  static const String _home = 'https://www.google.com/';

  InAppWebViewController? _web;
  final TextEditingController _address = TextEditingController();
  final List<_Found> _found = [];

  /// Quality playlists of caught main playlists (not shown on their own).
  final Set<String> _levels = {};
  double _progress = 0;
  bool _loading = false;
  String _pageUrl = '';
  String _title = '';
  int _pulse = 0;

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  void _onMedia(List<dynamic> args) {
    if (args.isEmpty || args.first is! Map) {
      return;
    }
    final m = args.first as Map;
    final url = '${m['url'] ?? ''}';
    final levels = [for (final l in m['levels'] as List? ?? const []) '$l'];
    if (url.isEmpty || _levels.contains(url)) {
      return;
    }
    final known = _found.where((f) => f.url == url).firstOrNull;
    if (known != null && levels.isEmpty) {
      return;
    }
    setState(() {
      // A main playlist's quality playlists are already among its choices: hide them.
      _levels.addAll(levels);
      _found.removeWhere((f) => _levels.contains(f.url));
      if (known != null) {
        known.allQualities = true;
        return;
      }
      // In the order caught: a page's main playlist comes before its quality playlists.
      _found.add(_Found(
        url: url,
        type: '${m['type'] ?? ''}'.toLowerCase(),
        page: '${m['page'] ?? _pageUrl}',
        title: '${m['title'] ?? ''}',
        allQualities: levels.isNotEmpty,
      ));
      _pulse++;
    });
    if (known == null) {
      HapticFeedback.lightImpact();
    }
  }

  /// A pop-up the page opened with a script: same-site and tapped loads here.
  void _onPopup(List<dynamic> args) {
    if (args.isNotEmpty && args.first is Map && (args.first as Map)['tapped'] != false) {
      _openIfSameSite('${(args.first as Map)['url'] ?? ''}');
    }
  }

  void _openIfSameSite(String? url) {
    final target = Uri.tryParse(url ?? '');
    if (target == null || !(target.isScheme('http') || target.isScheme('https')) || target.host.isEmpty) {
      return;
    }
    if (siteOf(target.host) == siteOf(Uri.tryParse(_pageUrl)?.host ?? '')) {
      _web?.loadUrl(urlRequest: URLRequest(url: WebUri(target.toString())));
    }
  }

  /// A web address as typed, or a search for the words.
  void _go(String text) {
    final input = text.trim();
    if (input.isEmpty) {
      return;
    }
    final looksLikeUrl = !input.contains(' ') && input.contains('.');
    final url = looksLikeUrl
        ? (RegExp(r'^https?://', caseSensitive: false).hasMatch(input) ? input : 'https://$input')
        : 'https://www.google.com/search?q=${Uri.encodeQueryComponent(input)}';
    FocusScope.of(context).unfocus();
    _web?.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
  }

  Future<String?> _cookiesFor(String url) async {
    try {
      final cookies = await CookieManager.instance().getCookies(url: WebUri(url));
      if (cookies.isEmpty) {
        return null;
      }
      return cookies.map((c) => '${c.name}=${c.value}').join('; ');
    } catch (_) {
      return null;
    }
  }

  /// A link the page offered as a download: shown on its own page, like caught videos.
  Future<void> _download(String url, {String? title}) async {
    HapticFeedback.selectionClick();
    final cookies = await _cookiesFor(url);
    if (!mounted) {
      return;
    }
    final from = LinkContext(referrer: _pageUrl, cookies: cookies, pageTitle: title ?? _title);
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => _FoundPage(
        found: [_Found(url: url, type: '', page: _pageUrl, title: title ?? _title)],
        onPick: (pageContext, picked) => showAddSheet(pageContext, picked?.url ?? url, from: from),
      ),
    ));
  }

  /// Opens the caught videos as their own page. Nothing is drawn over the web
  /// page itself: on Android, sheets over a web view can end up hidden behind it.
  Future<void> _showFound() async {
    HapticFeedback.selectionClick();
    final found = List<_Found>.of(_found);
    final pageUrl = _pageUrl;
    final pageTitle = _title;
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => _FoundPage(
        found: found,
        onPick: (pageContext, picked) async {
          final url = picked?.url ?? pageUrl;
          final title = (picked == null || picked.title.isEmpty) ? pageTitle : picked.title;
          final cookies = await _cookiesFor(url);
          if (!pageContext.mounted) {
            return;
          }
          await showAddSheet(
            pageContext,
            url,
            from: LinkContext(
              referrer: picked?.page ?? pageUrl,
              cookies: cookies,
              pageTitle: title,
              isStream: picked?.kind.startsWith('Stream') ?? false,
            ),
          );
        },
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) {
          return;
        }
        final navigator = Navigator.of(context);
        if (await _web?.canGoBack() ?? false) {
          await _web!.goBack();
        } else {
          navigator.pop();
        }
      },
      child: Scaffold(
        body: GlassBackground(
          child: SafeArea(
            bottom: false,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
                  child: GlassPanel(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                    borderRadius: 20,
                    child: Row(
                      children: [
                        IconButton(
                          tooltip: 'Close browser',
                          icon: const Icon(Icons.close_rounded),
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                        Expanded(
                          child: TextField(
                            controller: _address,
                            keyboardType: TextInputType.url,
                            textInputAction: TextInputAction.go,
                            autocorrect: false,
                            onSubmitted: _go,
                            onTap: () => _address.selection =
                                TextSelection(baseOffset: 0, extentOffset: _address.text.length),
                            decoration: const InputDecoration(
                              hintText: 'Search or type a web address',
                              isDense: true,
                              contentPadding: EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: _loading ? 'Stop' : 'Reload',
                          icon: Icon(_loading ? Icons.close_rounded : Icons.refresh_rounded),
                          onPressed: () => _loading ? _web?.stopLoading() : _web?.reload(),
                        ),
                      ],
                    ),
                  ),
                ),
                SizedBox(
                  height: 3,
                  child: AnimatedOpacity(
                    opacity: _loading ? 1 : 0,
                    duration: const Duration(milliseconds: 300),
                    child: LinearProgressIndicator(value: _progress == 0 ? null : _progress),
                  ),
                ),
                Expanded(
                  child: ClipRRect(
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
                    child: InAppWebView(
                      initialUrlRequest: URLRequest(url: WebUri(widget.initialUrl ?? _home)),
                      initialSettings: InAppWebViewSettings(
                        javaScriptEnabled: true,
                        mediaPlaybackRequiresUserGesture: false,
                        allowsInlineMediaPlayback: true,
                        useOnDownloadStart: true,
                        supportMultipleWindows: true,
                        // Keep Android's default (hybrid) mode: in texture mode the page's
                        // video shows black. Nothing is drawn over the page except the
                        // Download button; caught videos open on their own page.
                      ),
                      initialUserScripts: UnmodifiableListView([
                        UserScript(
                          source: snifferJs,
                          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
                          forMainFrameOnly: false,
                        ),
                      ]),
                      onWebViewCreated: (controller) {
                        _web = controller;
                        controller.addJavaScriptHandler(handlerName: 'mdmMedia', callback: _onMedia);
                        controller.addJavaScriptHandler(handlerName: 'mdmPopup', callback: _onPopup);
                      },
                      onLoadStart: (controller, url) => setState(() {
                        _loading = true;
                        _found.clear();
                        _levels.clear();
                        _pageUrl = url?.toString() ?? _pageUrl;
                        _address.text = _pageUrl;
                      }),
                      onLoadStop: (controller, url) => setState(() => _loading = false),
                      onProgressChanged: (controller, progress) => setState(() => _progress = progress / 100),
                      onTitleChanged: (controller, title) => _title = title ?? '',
                      onUpdateVisitedHistory: (controller, url, _) {
                        _pageUrl = url?.toString() ?? _pageUrl;
                        if (!FocusScope.of(context).hasFocus) {
                          _address.text = _pageUrl;
                        }
                      },
                      // Free video sites open ad pop-ups on almost every tap. A new
                      // window for the same site (an episode link) loads here; one
                      // for another site (an ad) is dropped.
                      // (Script pop-ups come through the page script instead: _onPopup.)
                      onCreateWindow: (controller, action) async {
                        _openIfSameSite(action.request.url?.toString());
                        return false;
                      },
                      // A link the page offers as a download: MDM takes it.
                      onDownloadStarting: (controller, request) {
                        _download(request.url.toString(), title: request.suggestedFilename);
                        return DownloadStartResponse(handled: true, action: DownloadStartResponseAction.CANCEL);
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        floatingActionButton: _CatchButton(count: _found.length, pulse: _pulse, onTap: _showFound),
        floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
        resizeToAvoidBottomInset: true,
        backgroundColor: theme.colorScheme.surface,
      ),
    );
  }
}

/// The floating button: "Find video" until something is caught, then
/// "Download · N", bouncing each time a new video appears.
class _CatchButton extends StatelessWidget {
  const _CatchButton({required this.count, required this.pulse, required this.onTap});

  final int count;
  final int pulse;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      key: ValueKey(pulse),
      tween: Tween(begin: 1.25, end: 1),
      duration: const Duration(milliseconds: 450),
      curve: Curves.elasticOut,
      builder: (context, scale, child) => Transform.scale(scale: scale, child: child),
      child: FloatingActionButton.extended(
        onPressed: onTap,
        icon: Icon(count == 0 ? Icons.travel_explore_rounded : Icons.download_rounded),
        label: Text(count == 0 ? 'Find video' : 'Download · $count'),
      ),
    );
  }
}

class _FoundPage extends StatelessWidget {
  const _FoundPage({required this.found, required this.onPick});

  final List<_Found> found;

  /// Called with the chosen video, or null for "find the video on this page".
  final Future<void> Function(BuildContext context, _Found? picked) onPick;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        title: const Text('Videos on this page'),
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
      ),
      body: GlassBackground(
        child: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
            children: [
              Text(
                found.isEmpty
                    ? 'Nothing caught yet. Go back, play the video, then try again.'
                    : 'Caught while the page played. Pick one to download.',
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
              const SizedBox(height: 14),
              for (final f in found)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: GlassCard(
                    onTap: () => onPick(context, f),
                    child: Row(
                      children: [
                        Icon(f.icon, color: theme.colorScheme.primary),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(f.kind, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                              Text(
                                [if (f.allQualities) 'All qualities', Uri.tryParse(f.url)?.host ?? f.url].join(' · '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ),
                        const Icon(Icons.download_rounded),
                      ],
                    ),
                  ),
                ),
              GlassCard(
                onTap: () => onPick(context, null),
                child: Row(
                  children: [
                    Icon(Icons.auto_awesome_rounded, color: theme.colorScheme.tertiary),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Find the video on this page',
                              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                          Text(
                            'Asks yt-dlp, which knows over 1,800 sites.',
                            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
