// iPhone test lab: downloads carry on in iOS's background downloader while
// MDM is off the screen (tool/lab/run.sh background). The app's lifecycle is
// played through MDM (inactive → hidden → paused); iOS's background session
// is real. Prints what it finds for the lab report.
// ignore_for_file: avoid_print, invalid_use_of_protected_member

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mdm/src/data/download_item.dart';
import 'package:mdm/src/data/download_manager.dart';
import 'package:mdm/src/platform/platform_bridge.dart';

const _file = 'https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/1080/Big_Buck_Bunny_1080_10s_30MB.mp4';
const _stream = 'https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_ts/master.m3u8';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  void lifecycle(List<AppLifecycleState> states) {
    for (final s in states) {
      binding.handleAppLifecycleStateChanged(s);
    }
  }

  late DownloadManager manager;

  String report() => [
        manager.handoffState,
        for (final i in manager.items)
          '${i.fileName}: ${i.status.name} ${i.downloaded} bytes, checkpoint ${i.checkpoint != null}, '
              'pieces ${i.media?.parts.map((p) => p.segmentsDone).join('/')}, error ${i.error}, '
              'log ${manager.logOf(i.id).join(' / ')}',
      ].join('\n');

  Future<void> until(String what, bool Function() done, {Duration limit = const Duration(minutes: 3)}) async {
    final clock = Stopwatch()..start();
    while (!done()) {
      if (clock.elapsed > limit) {
        fail('Timed out waiting for: $what\n${report()}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  testWidgets('downloads go on while MDM is away', (tester) async {
    if (binding.lifecycleState != AppLifecycleState.resumed) {
      lifecycle([AppLifecycleState.inactive, AppLifecycleState.resumed]);
    }
    manager = DownloadManager(platform: PlatformBridge());
    await manager.init();
    // Slow MDM's own connections, so most of the file is left for iOS.
    manager.updateSettings((s) => s.speedLimitKBps = 1024);
    final file = manager.add(url: _file);
    await until('the file started', () => file.checkpoint != null && file.downloaded > 0);
    // A mid quality: big enough that MDM leaves while most of it is left.
    final found = await manager.findStream(_stream, const {}, 'bipbop');
    final choice = found!.$2.firstWhere((c) => c.label == '540p', orElse: () => found.$2[found.$2.length ~/ 2]);
    final stream = manager.addMedia(found.$1, choice, pageUrl: _stream);
    print('LAB stream quality: ${choice.label}, ${stream.media!.parts.length} parts');
    await until('the stream started', () => stream.media!.parts.first.segmentsDone >= 2);
    final before = (file.downloaded, stream.media!.parts.first.segmentsDone);
    final clock = Stopwatch()..start();
    lifecycle([AppLifecycleState.inactive]);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    lifecycle([AppLifecycleState.hidden, AppLifecycleState.paused]);
    print('LAB left the screen at ${before.$1} bytes of the file and ${before.$2} stream pieces');
    print('LAB ${report()}');

    // iOS finishes the pieces and tells MDM, which finishes both while "away".
    await until('both finished', () =>
        file.status == DownloadStatus.completed && stream.status == DownloadStatus.completed);
    print('LAB both finished ${clock.elapsed.inSeconds} s after leaving the screen');
    for (final item in [file, stream]) {
      print('LAB ${item.fileName}: ${manager.logOf(item.id).where((l) => l.contains('iOS')).join(' / ')}');
    }
    lifecycle([AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]);

    expect(manager.logOf(file.id).any((l) => l.contains('while MDM was away')), isTrue);
    expect(manager.logOf(stream.id).any((l) => l.contains('while MDM was away')), isTrue);

    // The file is exactly the server's.
    final client = HttpClient();
    final response = await (await client.getUrl(Uri.parse(_file))).close();
    final want = await sha256.bind(response).first;
    client.close();
    final got = await sha256.bind(File(file.path).openRead()).first;
    print('LAB file: ${await File(file.path).length()} bytes, same as the server: ${got == want}');
    expect(got, want);
    final mp4 = await File(stream.path).length();
    print('LAB stream: ${stream.fileName}, $mp4 bytes');
    expect(mp4, greaterThan(10 << 20));
  }, timeout: const Timeout(Duration(minutes: 12)));
}
