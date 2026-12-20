import 'package:flutter_test/flutter_test.dart';
import 'package:mdm/src/data/handoff.dart';
import 'package:mdm/src/engine/segments.dart';

void main() {
  test('unfinished bytes are cut into small pieces', () {
    const segments = [SegState(0, 100, 100), SegState(100, 130, 300), SegState(300, 300, 350)];
    expect(unfinishedRanges(segments, chunk: 100), [(130, 230), (230, 300), (300, 350)]);
  });

  test('pieces finished in the background count as downloaded', () {
    const segments = [SegState(0, 30, 100), SegState(100, 100, 200)];
    // Some pieces came back, with holes between them.
    final marked = markWritten(segments, [(30, 50), (60, 70), (100, 200)]);
    expect(marked, const [SegState(0, 50, 60), SegState(60, 70, 100), SegState(100, 200, 200)]);
    expect(SegmentMap.fromStates(marked).writtenTotal, 50 + 10 + 100);
    // All of them: the download is complete.
    final all = markWritten(segments, unfinishedRanges(segments, chunk: 16));
    expect(SegmentMap.fromStates(all).allDone, isTrue);
  });
}
