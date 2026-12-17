import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../data/categories.dart';
import '../data/download_item.dart';
import '../util/format.dart';
import 'details_sheet.dart';
import 'glass.dart';
import 'scope.dart';

/// One row of the download list: icon, name, status line, progress and a quick action.
class DownloadCard extends StatelessWidget {
  const DownloadCard({super.key, required this.item});

  final DownloadItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = categoryStyle(item.category);
    return Dismissible(
      key: ValueKey('dismiss-${item.id}'),
      direction: DismissDirection.endToStart,
      confirmDismiss: (_) => confirmRemove(context, item),
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 24),
        decoration: BoxDecoration(
          color: theme.colorScheme.errorContainer.withValues(alpha: 0.8),
          borderRadius: BorderRadius.circular(22),
        ),
        child: Icon(Icons.delete_rounded, color: theme.colorScheme.onErrorContainer),
      ),
      child: GlassCard(
        onTap: () => showDetails(context, item.id),
        child: Row(
          children: [
            Hero(
              tag: 'icon-${item.id}',
              child: Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  color: style.color.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(style.icon, color: style.color),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 250),
                    child: Text(
                      statusLine(item),
                      key: ValueKey(item.status),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: item.status == DownloadStatus.failed
                            ? theme.colorScheme.error
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  if (item.status != DownloadStatus.completed) ...[
                    const SizedBox(height: 8),
                    ProgressLine(item: item, color: style.color),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 4),
            QuickAction(item: item),
          ],
        ),
      ),
    );
  }
}

/// A rounded progress bar that glides to each new value.
class ProgressLine extends StatelessWidget {
  const ProgressLine({super.key, required this.item, required this.color, this.height = 6});

  final DownloadItem item;
  final Color color;
  final double height;

  @override
  Widget build(BuildContext context) {
    final fraction = item.fraction;
    final active = item.status == DownloadStatus.running;
    final barColor = item.status == DownloadStatus.failed ? Theme.of(context).colorScheme.error : color;
    return ClipRRect(
      borderRadius: BorderRadius.circular(height),
      child: SizedBox(
        height: height,
        child: fraction == null && active
            ? LinearProgressIndicator(color: barColor, backgroundColor: barColor.withValues(alpha: 0.15))
            : TweenAnimationBuilder<double>(
                tween: Tween(end: fraction ?? 0),
                duration: const Duration(milliseconds: 450),
                curve: Curves.easeOutCubic,
                builder: (context, value, _) => LinearProgressIndicator(
                  value: value,
                  color: active ? barColor : barColor.withValues(alpha: 0.55),
                  backgroundColor: barColor.withValues(alpha: 0.15),
                ),
              ),
      ),
    );
  }
}

/// The one-tap action for a row: pause, resume, retry or open.
class QuickAction extends StatelessWidget {
  const QuickAction({super.key, required this.item});

  final DownloadItem item;

  @override
  Widget build(BuildContext context) {
    final manager = ManagerScope.read(context);
    final (icon, tooltip, action) = switch (item.status) {
      DownloadStatus.running || DownloadStatus.queued => (Icons.pause_rounded, 'Pause', () => manager.pause(item.id)),
      DownloadStatus.paused => (Icons.play_arrow_rounded, 'Resume', () => manager.resume(item.id)),
      DownloadStatus.failed => (Icons.refresh_rounded, 'Retry', () => manager.resume(item.id)),
      DownloadStatus.completed => (Icons.open_in_new_rounded, 'Open', () => openItem(context, item)),
    };
    return IconButton.filledTonal(
      tooltip: tooltip,
      onPressed: () {
        HapticFeedback.selectionClick();
        action();
      },
      icon: AnimatedSwitcher(
        duration: const Duration(milliseconds: 200),
        transitionBuilder: (child, animation) => ScaleTransition(scale: animation, child: child),
        child: Icon(icon, key: ValueKey(icon)),
      ),
    );
  }
}

/// "45% · 12.3 MB of 27 MB · 3.1 MB/s · 5s left", or the state in words.
String statusLine(DownloadItem item) {
  final size = item.size;
  final of = size == null ? formatBytes(item.downloaded) : '${formatBytes(item.downloaded)} of ${formatBytes(size)}';
  if (item.status == DownloadStatus.running && item.stage != null) {
    return item.stage!;
  }
  return switch (item.status) {
    DownloadStatus.running => [
        if (item.fraction != null) '${(item.fraction! * 100).floor()}%',
        of,
        if (item.speed > 0) formatSpeed(item.speed),
        if (item.eta != null) '${formatEta(item.eta!)} left',
      ].join(' · '),
    DownloadStatus.queued => 'Waiting · $of',
    DownloadStatus.paused => 'Paused · $of',
    DownloadStatus.failed => item.error ?? 'Failed',
    DownloadStatus.completed => [
        if (size != null) formatBytes(size),
        item.category.label,
        if (item.completedAt != null) _when(item.completedAt!),
      ].join(' · '),
  };
}

String _when(DateTime t) {
  final now = DateTime.now();
  final d = now.difference(t);
  if (d.inMinutes < 1) {
    return 'just now';
  }
  if (d.inHours < 1) {
    return '${d.inMinutes} min ago';
  }
  if (d.inDays < 1 && now.day == t.day) {
    return 'today ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }
  return '${t.day}/${t.month}/${t.year}';
}

/// Opens a finished file in another app.
Future<void> openItem(BuildContext context, DownloadItem item) async {
  final messenger = ScaffoldMessenger.of(context);
  final ok = await ManagerScope.read(context).platform.openFile(item.path, mimeOf(item.fileName));
  if (!ok) {
    messenger.showSnackBar(const SnackBar(content: Text('No app on this phone can open this file.')));
  }
}

/// Asks whether to remove a download, and its file. Returns true when removed.
Future<bool> confirmRemove(BuildContext context, DownloadItem item) async {
  final manager = ManagerScope.read(context);
  final done = item.status == DownloadStatus.completed;
  final choice = await showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Remove download?'),
      content: Text(item.fileName, maxLines: 3, overflow: TextOverflow.ellipsis),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        if (done) TextButton(onPressed: () => Navigator.pop(context, 'list'), child: const Text('Keep file')),
        FilledButton(
          onPressed: () => Navigator.pop(context, 'file'),
          child: Text(done ? 'Delete file' : 'Remove'),
        ),
      ],
    ),
  );
  if (choice == null) {
    return false;
  }
  HapticFeedback.mediumImpact();
  await manager.remove(item.id, deleteFile: choice == 'file');
  return true;
}
