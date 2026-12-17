import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mdm/src/app.dart';
import 'package:mdm/src/data/download_manager.dart';
import 'package:mdm/src/platform/platform_bridge.dart';

void main() {
  testWidgets('home screen shows the link box and the empty list', (tester) async {
    final dir = await tester.runAsync(() => Directory.systemTemp.createTemp('mdm_ui_'));
    final manager = DownloadManager(platform: PlatformBridge(fallbackDir: dir!.path));
    await tester.runAsync(manager.init);
    await tester.pumpWidget(MdmApp(manager: manager));
    await tester.pump();

    expect(find.text('MDM'), findsOneWidget);
    expect(find.text('Paste a video link'), findsOneWidget);
    expect(find.text('No downloads yet'), findsOneWidget);

    await tester.tap(find.text('Download'));
    await tester.pump();
    expect(find.text('Paste a link first.'), findsOneWidget);

    await tester.runAsync(() => dir.delete(recursive: true));
  });
}
