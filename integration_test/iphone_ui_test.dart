// iPhone test lab: MDM used through its screens, as a person would
// (tool/lab/run.sh ui): paste a link, pick a quality, wait, check the file.
// ignore_for_file: avoid_print

import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mdm/src/app.dart';
import 'package:mdm/src/data/download_item.dart';
import 'package:mdm/src/data/download_manager.dart';
import 'package:mdm/src/platform/platform_bridge.dart';

const _stream = 'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8';
const _file = 'https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/360/Big_Buck_Bunny_360_10s_1MB.mp4';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('paste a link, pick a quality, get the file', (tester) async {
    final manager = DownloadManager(platform: PlatformBridge());
    await tester.pumpWidget(MdmApp(manager: manager));
    await manager.init();

    Future<void> waitFor(String what, bool Function() done, {Duration limit = const Duration(minutes: 3)}) async {
      final clock = Stopwatch()..start();
      while (!done()) {
        if (clock.elapsed > limit) {
          final texts = find.byType(Text).evaluate().map((e) => (e.widget as Text).data).whereType<String>();
          fail('Timed out waiting for $what. On screen: ${texts.take(60).join(' | ')}\n'
              '${manager.handoffState}\n${manager.items.map((i) => '${i.fileName}: ${i.status.name} ${i.downloaded} ${i.error ?? ''}').join('\n')}');
        }
        await tester.pump(const Duration(milliseconds: 250));
      }
    }

    Future<DownloadItem> download(String link, Finder pick) async {
      final before = manager.items.length;
      await tester.enterText(find.byType(TextField).first, link);
      await tester.pump();
      await tester.tap(find.text('Download').first);
      await waitFor('the choice ($pick)', () => pick.evaluate().isNotEmpty);
      final clock = Stopwatch()..start();
      await tester.ensureVisible(pick.first);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(pick.first);
      await waitFor('the download to be added', () => manager.items.length > before);
      final item = manager.items.first;
      await waitFor('${item.fileName} to finish', () =>
          item.status == DownloadStatus.completed || item.status == DownloadStatus.failed);
      final size = await File(item.path).length();
      print('LAB ${item.fileName}: ${item.status.name} in ${clock.elapsed.inSeconds} s, $size bytes'
          '${item.error == null ? '' : ', error: ${item.error}'}');
      expect(item.status, DownloadStatus.completed);
      return item;
    }

    // A stream: yt-dlp inside MDM reads it, the menu shows its qualities,
    // MDM's stream downloader fetches it and turns it into an MP4.
    final stream = await download(_stream, find.text('184p'));
    expect(stream.fileName, endsWith('.mp4'));
    expect(await File(stream.path).length(), greaterThan(10 << 20));

    // A plain file: name and size first, then "Start download".
    final file = await download(_file, find.text('Start download'));
    final client = HttpClient();
    final head = await (await client.headUrl(Uri.parse(_file))).close();
    client.close();
    expect(await File(file.path).length(), head.contentLength);
    final texts = find.byType(Text).evaluate().map((e) => (e.widget as Text).data).whereType<String>();
    print('LAB home screen now: ${texts.take(30).join(' | ')}');
  }, timeout: const Timeout(Duration(minutes: 12)));
}
