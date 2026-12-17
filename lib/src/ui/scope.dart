import 'package:material_ui/material_ui.dart';

import '../data/download_manager.dart';

/// Gives every screen access to the [DownloadManager], rebuilding them when it changes.
class ManagerScope extends InheritedNotifier<DownloadManager> {
  const ManagerScope({super.key, required DownloadManager manager, required super.child}) : super(notifier: manager);

  /// The manager, rebuilding [context] when it changes.
  static DownloadManager of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ManagerScope>()!.notifier!;

  /// The manager, without rebuilding (for button handlers).
  static DownloadManager read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ManagerScope>()!.notifier!;
}
