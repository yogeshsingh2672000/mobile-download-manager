import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../data/categories.dart';
import '../data/download_item.dart';
import '../data/download_manager.dart';
import '../util/format.dart';
import 'add_sheet.dart';
import 'browser_screen.dart';
import 'download_card.dart';
import 'glass.dart';
import 'scope.dart';
import 'settings_screen.dart';

/// The main screen: paste a link, see every download.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

enum _Filter { all, active, done, video, audio, documents, other }

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final TextEditingController _link = TextEditingController();
  StreamSubscription<String>? _shares;
  _Filter _filter = _Filter.all;

  /// A copied link MDM could download (Android shows it; iPhone only knows there is text).
  String? _clipLink;
  bool _clipHasText = false;
  String? _lastClip;

  bool get _isIOS => defaultTargetPlatform == TargetPlatform.iOS;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final platform = ManagerScope.read(context).platform;
      _shares = platform.sharedTexts.listen(_onShared);
      final initial = await platform.initialSharedText();
      if (initial != null) {
        _onShared(initial);
      } else {
        _checkClipboard();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _shares?.cancel();
    _link.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkClipboard();
    }
  }

  void _onShared(String text) {
    final link = findLink(text);
    if (link == null || !mounted) {
      return;
    }
    Navigator.of(context).popUntil((r) => r.isFirst);
    showAddSheet(context, link);
  }

  Future<void> _checkClipboard() async {
    if (_isIOS) {
      // Reading would show iPhone's paste prompt; only ask whether there is text.
      final has = await Clipboard.hasStrings();
      if (mounted) {
        setState(() => _clipHasText = has);
      }
      return;
    }
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final link = findLink(data?.text ?? '');
    if (!mounted || link == null || link == _lastClip) {
      return;
    }
    setState(() => _clipLink = link);
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (!mounted || text.isEmpty) {
      return;
    }
    _link.text = findLink(text) ?? text;
    _link.selection = TextSelection.collapsed(offset: _link.text.length);
    setState(() => _clipHasText = false);
  }

  void _download([String? text]) {
    final link = findLink(text ?? _link.text);
    if (link == null) {
      HapticFeedback.heavyImpact();
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('Paste a link first.')));
      return;
    }
    HapticFeedback.lightImpact();
    FocusScope.of(context).unfocus();
    setState(() {
      _lastClip = link;
      _clipLink = null;
    });
    _link.clear();
    showAddSheet(context, link);
  }

  List<DownloadItem> _visible(List<DownloadItem> items) => items.where((i) {
        return switch (_filter) {
          _Filter.all => true,
          _Filter.active => i.status != DownloadStatus.completed,
          _Filter.done => i.status == DownloadStatus.completed,
          _Filter.video => i.category == FileCategory.video,
          _Filter.audio => i.category == FileCategory.audio,
          _Filter.documents => i.category == FileCategory.document,
          _Filter.other => !const {FileCategory.video, FileCategory.audio, FileCategory.document}.contains(i.category),
        };
      }).toList();

  @override
  Widget build(BuildContext context) {
    final manager = ManagerScope.of(context);
    final visible = _visible(manager.items);
    final running = manager.items.where((i) => i.status == DownloadStatus.running).toList();
    final speed = running.fold<double>(0, (sum, i) => sum + i.speed);
    // Back on the main screen hides MDM instead of closing its screen, so
    // coming back is instant and nothing has to be rebuilt.
    return PopScope(
      canPop: !Platform.isAndroid,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          manager.platform.moveToBack();
        }
      },
      child: _scaffold(context, manager, visible, running, speed),
    );
  }

  Widget _scaffold(
    BuildContext context,
    DownloadManager manager,
    List<DownloadItem> visible,
    List<DownloadItem> running,
    double speed,
  ) {
    return Scaffold(
      body: GlassBackground(
        child: SafeArea(
          bottom: false,
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
                sliver: SliverList.list(
                  children: [
                    const _Header(),
                    const SizedBox(height: 20),
                    _LinkBar(controller: _link, onPaste: _paste, onDownload: _download),
                    _ClipboardHint(
                      link: _clipLink,
                      iosPaste: _isIOS && _clipHasText,
                      onUse: () => _clipLink != null ? _download(_clipLink) : _paste(),
                      onDismiss: () => setState(() {
                        _lastClip = _clipLink;
                        _clipLink = null;
                        _clipHasText = false;
                      }),
                    ),
                    const SizedBox(height: 18),
                    AnimatedSize(
                      duration: const Duration(milliseconds: 250),
                      child: running.isEmpty && !manager.items.any((i) => i.status == DownloadStatus.paused)
                          ? const SizedBox(width: double.infinity)
                          : _SummaryBar(running: running.length, speed: speed),
                    ),
                    _FilterChips(value: _filter, onChanged: (f) => setState(() => _filter = f)),
                    const SizedBox(height: 12),
                  ],
                ),
              ),
              if (!manager.ready)
                const SliverFillRemaining(hasScrollBody: false, child: Center(child: CircularProgressIndicator()))
              else if (visible.isEmpty)
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  sliver: SliverToBoxAdapter(child: _EmptyState(filtered: manager.items.isNotEmpty)),
                )
              else
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(20, 0, 20, 32 + MediaQuery.paddingOf(context).bottom),
                  sliver: SliverList.separated(
                    itemCount: visible.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, i) => _Appear(
                      key: ValueKey(visible[i].id),
                      child: DownloadCard(item: visible[i]),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        GlassPanel(
          padding: const EdgeInsets.all(12),
          borderRadius: 18,
          child: Icon(Icons.download_for_offline_rounded, color: theme.colorScheme.primary, size: 28),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'MDM',
                style: theme.textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w800, letterSpacing: 1.5),
              ),
              Text(
                'Mobile Download Manager',
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
        IconButton.filledTonal(
          tooltip: 'Browser: find videos on any site',
          icon: const Icon(Icons.travel_explore_rounded),
          onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const BrowserScreen())),
        ),
        const SizedBox(width: 6),
        IconButton.filledTonal(
          tooltip: 'Settings',
          icon: const Icon(Icons.tune_rounded),
          onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen())),
        ),
      ],
    );
  }
}

class _LinkBar extends StatelessWidget {
  const _LinkBar({required this.controller, required this.onPaste, required this.onDownload});

  final TextEditingController controller;
  final VoidCallback onPaste;
  final void Function([String? text]) onDownload;

  @override
  Widget build(BuildContext context) {
    return GlassPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: controller,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.go,
            autocorrect: false,
            onSubmitted: (_) => onDownload(),
            decoration: InputDecoration(
              hintText: 'Paste a video link',
              prefixIcon: const Icon(Icons.link_rounded),
              suffixIcon: IconButton(tooltip: 'Paste', icon: const Icon(Icons.content_paste_rounded), onPressed: onPaste),
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: () => onDownload(),
            icon: const Icon(Icons.download_rounded),
            label: const Text('Download'),
          ),
        ],
      ),
    );
  }
}

class _ClipboardHint extends StatelessWidget {
  const _ClipboardHint({required this.link, required this.iosPaste, required this.onUse, required this.onDismiss});

  final String? link;
  final bool iosPaste;
  final VoidCallback onUse;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final show = link != null || iosPaste;
    final theme = Theme.of(context);
    return AnimatedSize(
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
      child: !show
          ? const SizedBox(width: double.infinity)
          : Padding(
              padding: const EdgeInsets.only(top: 12),
              child: GlassCard(
                onTap: onUse,
                padding: const EdgeInsets.fromLTRB(14, 8, 4, 8),
                child: Row(
                  children: [
                    Icon(Icons.content_paste_go_rounded, color: theme.colorScheme.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        link == null ? 'Paste the link you copied' : 'Download copied link?\n$link',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                    IconButton(tooltip: 'Not now', icon: const Icon(Icons.close_rounded), onPressed: onDismiss),
                  ],
                ),
              ),
            ),
    );
  }
}

class _SummaryBar extends StatelessWidget {
  const _SummaryBar({required this.running, required this.speed});

  final int running;
  final double speed;

  @override
  Widget build(BuildContext context) {
    final manager = ManagerScope.read(context);
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: GlassCard(
        padding: const EdgeInsets.fromLTRB(16, 6, 6, 6),
        child: Row(
          children: [
            Icon(Icons.speed_rounded, color: theme.colorScheme.primary),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                running == 0 ? 'Nothing downloading' : '$running downloading · ${formatSpeed(speed)}',
                style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            TextButton(
              onPressed: running > 0 ? manager.pauseAll : manager.resumeAll,
              child: Text(running > 0 ? 'Pause all' : 'Resume all'),
            ),
          ],
        ),
      ),
    );
  }
}

class _FilterChips extends StatelessWidget {
  const _FilterChips({required this.value, required this.onChanged});

  final _Filter value;
  final ValueChanged<_Filter> onChanged;

  static const _labels = {
    _Filter.all: 'All',
    _Filter.active: 'Active',
    _Filter.done: 'Done',
    _Filter.video: 'Videos',
    _Filter.audio: 'Music',
    _Filter.documents: 'Documents',
    _Filter.other: 'Other',
  };

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 40,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          for (final f in _Filter.values)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                label: Text(_labels[f]!),
                selected: value == f,
                onSelected: (_) {
                  HapticFeedback.selectionClick();
                  onChanged(f);
                },
              ),
            ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.filtered});

  final bool filtered;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return GlassPanel(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 40),
      child: Column(
        children: [
          Icon(Icons.cloud_download_outlined, size: 56, color: theme.colorScheme.primary.withValues(alpha: 0.8)),
          const SizedBox(height: 16),
          Text(filtered ? 'Nothing here' : 'No downloads yet', style: theme.textTheme.titleMedium),
          const SizedBox(height: 6),
          Text(
            filtered ? 'No downloads match this filter.' : 'Paste a link above, or share one to MDM from any app.',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

/// Slides and fades a new row in, once.
class _Appear extends StatelessWidget {
  const _Appear({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 350),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(offset: Offset(0, 16 * (1 - t)), child: child),
      ),
      child: child,
    );
  }
}
