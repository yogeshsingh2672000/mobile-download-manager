import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mdm/src/data/download_item.dart';
import 'package:mdm/src/data/download_manager.dart';
import 'package:mdm/src/engine/engine.dart';
import 'package:mdm/src/platform/platform_bridge.dart';

import 'support/test_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a paused download survives an app restart and finishes', () async {
    HttpOverrides.global = null;
    final server = await TestServer.start();
    final dir = await Directory.systemTemp.createTemp('mdm_manager_');
    const config = EngineConfig(minSegmentSize: 64 * 1024, checkpointInterval: Duration(milliseconds: 200));
    try {
      // First "app run": start a slow download, then pause it.
      final first = DownloadManager(platform: PlatformBridge(fallbackDir: dir.path), engineConfig: config);
      await first.init();
      first.updateSettings((s) => s.speedLimitKBps = 2048);
      final item = first.add(url: server.url('/file.bin?slow=1'));
      await _until(() => item.downloaded > 512 * 1024);
      first.pause(item.id);
      await _until(() => item.status == DownloadStatus.paused);
      await first.flush();
      expect(item.checkpoint, isNotNull);

      // Second "app run": the list comes back and the download resumes to the end.
      final second = DownloadManager(platform: PlatformBridge(fallbackDir: dir.path), engineConfig: config);
      await second.init();
      second.updateSettings((s) => s.speedLimitKBps = 0);
      final restored = second.byId(item.id)!;
      expect(restored.status, DownloadStatus.paused);
      second.resume(restored.id);
      await _until(() => restored.status == DownloadStatus.completed);
      expect(await File(restored.path).readAsBytes(), server.data);
      second.dispose();
      first.dispose();
    } finally {
      await server.close();
      await dir.delete(recursive: true);
    }
  });
}

Future<void> _until(bool Function() condition, {Duration timeout = const Duration(seconds: 30)}) async {
  final end = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(end)) {
      throw TimeoutException('condition not met');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}
