import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mdm/src/app.dart';

void main() {
  testWidgets('home screen shows the app name and the link box', (tester) async {
    await tester.pumpWidget(const MdmApp());

    expect(find.text('MDM'), findsOneWidget);
    expect(find.text('Paste a video link'), findsOneWidget);
    expect(find.text('No downloads yet'), findsOneWidget);
  });

  testWidgets('Download with an empty box asks for a link', (tester) async {
    await tester.pumpWidget(const MdmApp());

    await tester.tap(find.text('Download'));
    await tester.pump();

    expect(find.text('Paste a link first.'), findsOneWidget);
  });

  testWidgets('Download with a link confirms it', (tester) async {
    await tester.pumpWidget(const MdmApp());

    await tester.enterText(find.byType(TextField), 'https://example.com/video.mp4');
    await tester.tap(find.text('Download'));
    await tester.pump();

    expect(find.text('Got it. Downloading arrives in the next phase.'), findsOneWidget);
  });
}
