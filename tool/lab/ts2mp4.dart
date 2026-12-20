// Lab helper: converts MPEG-TS files to an MP4 with MDM's own converter.
//   dart run tool/lab/ts2mp4.dart out.mp4 video.ts [sound.ts]
// ignore_for_file: avoid_print

import 'package:mdm/src/media/ts_mp4.dart';

Future<void> main(List<String> args) async {
  final clock = Stopwatch()..start();
  await tsToMp4(args.sublist(1), args.first);
  print('Converted in ${clock.elapsedMilliseconds} ms');
}
