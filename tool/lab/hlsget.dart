// Lab helper: downloads an HLS stream with MDM's own stream downloader, then
// turns it into an MP4 the way the iPhone app does.
//   dart run tool/lab/hlsget.dart <playlist url> <output.mp4> [low|high]
// ignore_for_file: avoid_print

import 'dart:io';

import 'package:mdm/src/media/hls.dart';
import 'package:mdm/src/media/ts_mp4.dart';

Future<void> main(List<String> args) async {
  final url = Uri.parse(args[0]);
  final output = args[1];
  final high = args.length > 2 && args[2] == 'high';
  final client = HttpClient();
  final clock = Stopwatch()..start();
  try {
    final parts = <Uri>[];
    final playlist = await fetchHlsPlaylist(client, url, const {});
    if (playlist is HlsMaster) {
      final variants = [...playlist.variants]..sort((a, b) => a.bandwidth.compareTo(b.bandwidth));
      final v = high ? variants.last : variants.first;
      print('Variant: ${v.width}x${v.height} ${v.bandwidth} bit/s ${v.codecs}');
      parts.add(v.uri);
      final audio = playlist.audioFor(v);
      if (audio != null) {
        print('Separate sound: ${audio.name} (${audio.language})');
        parts.add(audio.uri);
      }
    } else {
      parts.add(url);
    }
    final files = <String>[];
    var fragmented = false;
    for (var i = 0; i < parts.length; i++) {
      final media = await fetchHlsPlaylist(client, parts[i], const {}) as HlsMedia;
      fragmented |= media.init != null;
      final path = '$output.part$i';
      final ok = await HlsDownload(
        client: client,
        playlist: parts[i],
        headers: const {},
        outputPath: path,
        onLog: (m) => print('  $m'),
      ).run();
      if (!ok) {
        throw StateError('download stopped');
      }
      print('Part $i: ${media.segments.length} pieces, ${File(path).lengthSync()} bytes');
      files.add(path);
    }
    print('Downloaded in ${clock.elapsed.inSeconds} s');
    if (fragmented) {
      // fMP4 pieces: already MP4; AVFoundation reads them as they are.
      for (var i = 0; i < files.length; i++) {
        File(files[i]).renameSync('$output.part$i.mp4');
      }
      print('Fragmented MP4 stream: kept the parts as .mp4');
      return;
    }
    clock.reset();
    await tsToMp4(files, output);
    print('Converted to MP4 in ${clock.elapsedMilliseconds} ms (${File(output).lengthSync()} bytes)');
  } finally {
    client.close(force: true);
  }
}
