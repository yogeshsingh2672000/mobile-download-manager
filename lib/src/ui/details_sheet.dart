import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../data/categories.dart';
import '../data/download_item.dart';
import '../engine/engine.dart';
import '../util/format.dart';
import 'download_card.dart';
import 'glass.dart';
import 'scope.dart';

/// Opens the details of a download; they update live while it runs.
Future<void> showDetails(BuildContext context, String id) =>
    showGlassSheet<void>(context, (_) => _DetailsSheet(id: id));

class _DetailsSheet extends StatelessWidget {
  const _DetailsSheet({required this.id});

  final String id;

  @override
  Widget build(BuildContext context) {
    final manager = ManagerScope.of(context);
    final item = manager.byId(id);
    if (item == null) {
      return const SizedBox(height: 120, child: Center(child: Text('This download was removed.')));
    }
    final theme = Theme.of(context);
    final style = categoryStyle(item.category);
    final log = manager.logOf(id);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 14, 22, 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Hero(
                tag: 'icon-${item.id}',
                child: Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(
                    color: style.color.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Icon(style.icon, color: style.color, size: 30),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.fileName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      statusLine(item),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: item.status == DownloadStatus.failed
                            ? theme.colorScheme.error
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          if (item.status != DownloadStatus.completed) ...[
            _SegmentBar(item: item, color: style.color),
            const SizedBox(height: 6),
            Text(
              'Each block is one piece of the file; bright parts are downloaded.',
              style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
          ],
          _Stats(item: item),
          if (item.connections.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text('Connections', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            for (final (i, c) in item.connections.indexed) _ConnectionRow(index: i + 1, info: c, color: style.color),
          ],
          const SizedBox(height: 18),
          _Actions(item: item),
          const SizedBox(height: 16),
          _InfoRow(label: 'Link', value: item.url, copy: true),
          _InfoRow(label: 'Saved in', value: item.dir),
          if (log.isNotEmpty)
            Theme(
              data: theme.copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text('Log', style: theme.textTheme.titleSmall),
                children: [
                  for (final line in log.reversed)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(line, style: theme.textTheme.bodySmall),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// IDM's segment map: one bar for the file, bright where pieces are downloaded.
class _SegmentBar extends StatelessWidget {
  const _SegmentBar({required this.item, required this.color});

  final DownloadItem item;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final segments = item.segments.isNotEmpty ? item.segments : (item.checkpoint?.segments ?? const <SegState>[]);
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        height: 22,
        child: CustomPaint(
          painter: _SegmentPainter(
            segments: segments,
            size: item.size,
            fraction: item.fraction,
            color: color,
            track: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.08),
          ),
        ),
      ),
    );
  }
}

class _SegmentPainter extends CustomPainter {
  _SegmentPainter({required this.segments, required this.size, required this.fraction, required this.color, required this.track});

  final List<SegState> segments;
  final int? size;
  final double? fraction;
  final Color color;
  final Color track;

  @override
  void paint(Canvas canvas, Size box) {
    canvas.drawRect(Offset.zero & box, Paint()..color = track);
    final fill = Paint()..color = color;
    final total = size;
    if (total == null || total <= 0 || segments.isEmpty) {
      if (fraction != null) {
        canvas.drawRect(Rect.fromLTWH(0, 0, box.width * fraction!, box.height), fill);
      }
      return;
    }
    final edge = Paint()
      ..color = color.withValues(alpha: 0.9)
      ..strokeWidth = 1.5;
    for (final s in segments) {
      final x0 = box.width * s.start / total;
      final x1 = box.width * s.written / total;
      canvas.drawRect(Rect.fromLTRB(x0, 0, x1, box.height), fill);
      if (s.start > 0) {
        canvas.drawLine(Offset(x0, 0), Offset(x0, box.height), edge..color = track.withValues(alpha: 0.6));
      }
    }
  }

  @override
  bool shouldRepaint(_SegmentPainter old) =>
      old.segments != segments || old.size != size || old.fraction != fraction || old.color != color;
}

class _Stats extends StatelessWidget {
  const _Stats({required this.item});

  final DownloadItem item;

  @override
  Widget build(BuildContext context) {
    final running = item.status == DownloadStatus.running;
    final tiles = <(String, String)>[
      ('Downloaded', formatBytes(item.downloaded)),
      ('Size', item.size == null ? 'Unknown' : formatBytes(item.size!)),
      if (running) ('Speed', formatSpeed(item.speed)),
      if (running) ('Time left', item.eta == null ? '…' : formatEta(item.eta!)),
      if (running) ('Connections', '${item.connections.length}'),
      ('Resume', item.resumable ? 'Supported' : 'Not supported'),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = (constraints.maxWidth - 20) / 3;
        return Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (final (label, value) in tiles)
              SizedBox(
                width: width,
                child: GlassCard(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(label, style: Theme.of(context).textTheme.labelSmall),
                      const SizedBox(height: 2),
                      Text(
                        value,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _ConnectionRow extends StatelessWidget {
  const _ConnectionRow({required this.index, required this.info, required this.color});

  final int index;
  final ConnectionInfo info;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final end = info.end;
    final length = end == null ? null : end - info.start;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: [
          SizedBox(width: 24, child: Text('#$index', style: Theme.of(context).textTheme.labelSmall)),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: length == null || length <= 0 ? null : (info.received / length).clamp(0, 1).toDouble(),
                minHeight: 5,
                color: color,
                backgroundColor: color.withValues(alpha: 0.15),
              ),
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            width: 82,
            child: Text(
              formatSpeed(info.speed),
              textAlign: TextAlign.end,
              style: Theme.of(context).textTheme.labelSmall,
            ),
          ),
        ],
      ),
    );
  }
}

class _Actions extends StatelessWidget {
  const _Actions({required this.item});

  final DownloadItem item;

  @override
  Widget build(BuildContext context) {
    final manager = ManagerScope.read(context);
    final done = item.status == DownloadStatus.completed;
    final buttons = <Widget>[
      if (item.status == DownloadStatus.running || item.status == DownloadStatus.queued)
        _ActionButton(icon: Icons.pause_rounded, label: 'Pause', onTap: () => manager.pause(item.id)),
      if (item.status == DownloadStatus.paused)
        _ActionButton(icon: Icons.play_arrow_rounded, label: 'Resume', onTap: () => manager.resume(item.id)),
      if (item.status == DownloadStatus.failed)
        _ActionButton(icon: Icons.refresh_rounded, label: 'Retry', onTap: () => manager.resume(item.id)),
      if (done) _ActionButton(icon: Icons.open_in_new_rounded, label: 'Open', onTap: () => openItem(context, item)),
      if (done)
        _ActionButton(
          icon: Icons.ios_share_rounded,
          label: 'Share',
          onTap: () => manager.platform.shareFile(item.path, mimeOf(item.fileName)),
        ),
      if (done && Theme.of(context).platform == TargetPlatform.iOS &&
          (item.category == FileCategory.video || item.category == FileCategory.image))
        _ActionButton(
          icon: Icons.photo_library_rounded,
          label: 'Photos',
          onTap: () async {
            final messenger = ScaffoldMessenger.of(context);
            final ok = await manager.platform.saveToPhotos(item.path);
            messenger.showSnackBar(SnackBar(content: Text(ok ? 'Saved to Photos.' : 'Could not save to Photos.')));
          },
        ),
      if (done) _ActionButton(icon: Icons.fingerprint_rounded, label: 'Checksum', onTap: () => _checksum(context)),
      _ActionButton(
        icon: Icons.delete_outline_rounded,
        label: 'Delete',
        onTap: () async {
          final navigator = Navigator.of(context);
          if (await confirmRemove(context, item)) {
            navigator.pop();
          }
        },
      ),
    ];
    return Wrap(spacing: 10, runSpacing: 10, children: buttons);
  }

  Future<void> _checksum(BuildContext context) async {
    final manager = ManagerScope.read(context);
    final algorithm = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final a in const ['SHA-256', 'SHA-1', 'MD5'])
              ListTile(title: Text(a), onTap: () => Navigator.pop(context, a)),
          ],
        ),
      ),
    );
    if (algorithm == null || !context.mounted) {
      return;
    }
    final result = manager.checksum(item, algorithm);
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(algorithm),
        content: FutureBuilder<String>(
          future: result,
          builder: (context, snap) => snap.hasData
              ? SelectableText(snap.data!, style: const TextStyle(fontFamily: 'monospace'))
              : snap.hasError
                  ? Text('Could not read the file: ${snap.error}')
                  : const LinearProgressIndicator(),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              final value = await result;
              await Clipboard.setData(ClipboardData(text: value));
              if (context.mounted) {
                Navigator.pop(context);
              }
            },
            child: const Text('Copy'),
          ),
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
        ],
      ),
    );
  }
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({required this.icon, required this.label, required this.onTap});

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return FilledButton.tonalIcon(
      onPressed: () {
        HapticFeedback.selectionClick();
        onTap();
      },
      icon: Icon(icon, size: 20),
      label: Text(label),
      style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12)),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value, this.copy = false});

  final String label;
  final String value;
  final bool copy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 72, child: Text(label, style: theme.textTheme.labelMedium)),
          Expanded(
            child: Text(value, maxLines: 3, overflow: TextOverflow.ellipsis, style: theme.textTheme.bodySmall),
          ),
          if (copy)
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: 'Copy',
              icon: const Icon(Icons.copy_rounded, size: 18),
              onPressed: () async {
                final messenger = ScaffoldMessenger.of(context);
                await Clipboard.setData(ClipboardData(text: value));
                messenger.showSnackBar(const SnackBar(content: Text('Link copied.')));
              },
            ),
        ],
      ),
    );
  }
}
