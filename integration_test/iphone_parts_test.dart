// iPhone test lab: MDM's iPhone-only parts, run inside the app on the
// simulator (tool/lab/run.sh parts). Prints what it finds for the lab report.
// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mdm/src/media/aes.dart';
import 'package:mdm/src/media/hls.dart';
import 'package:mdm/src/media/media_info.dart';
import 'package:mdm/src/media/quality.dart';
import 'package:mdm/src/platform/platform_bridge.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final platform = PlatformBridge();

  testWidgets('Apple AES matches MDM\'s own', (tester) async {
    final random = Random(7);
    Uint8List bytes(int n) => Uint8List.fromList(List.generate(n, (_) => random.nextInt(256)));
    final key = bytes(16);
    final iv = bytes(16);
    final data = bytes(1 << 20);
    final clock = Stopwatch()..start();
    final apple = await platform.aesDecrypt(data, key, iv);
    final appleMs = clock.elapsedMilliseconds;
    final dart = Aes128Cbc(key).decrypt(data, iv);
    expect(apple, isNotNull);
    expect(apple, equals(dart));
    print('LAB aes: 1 MB decrypted by CommonCrypto in $appleMs ms, same as Dart');
  });

  Future<void> lookUp(String name, String url, {bool youtube = false}) async {
    final clock = Stopwatch()..start();
    try {
      final json = await platform.extract(url);
      final info = MediaInfo.fromYtdlpJson(json);
      final choices = qualityChoices(info, appleOnly: true, mp3: false);
      print('LAB $name: "${info.title}" ${info.formats.length} formats in ${clock.elapsed.inSeconds} s; '
          'iPhone menu: ${choices.map((c) => '${c.label}/${c.container}${c.hls ? '/hls' : c.viaYtdlp ? '/ytdlp' : ''}').join(', ')}');
      if (youtube) {
        final raw = jsonDecode(json) as Map<String, dynamic>;
        final https = (raw['formats'] as List).where((f) => f['protocol'] == 'https').length;
        print('LAB $name: $https plain-file formats');
      }
    } on MediaToolError catch (e) {
      print('LAB $name FAILED after ${clock.elapsed.inSeconds} s: ${e.message.split('\n').take(3).join(' | ')}');
    }
  }

  testWidgets('yt-dlp inside MDM', (tester) async {
    await lookUp('stream', 'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8');
    // YouTube asks GitHub's computers to sign in ("not a bot"); from a home
    // connection it answers. The puzzle check below covers what this can't.
    await lookUp('youtube', 'https://www.youtube.com/watch?v=jNQXAC9IVRw', youtube: true);
    print('LAB python log:\n${await platform.ytdlpLog()}');
  }, timeout: const Timeout(Duration(minutes: 15)));

  testWidgets('YouTube puzzles solved by the iPhone\'s JavaScript engine', (tester) async {
    // Answers worked out with Node on a PC for player 32ecd6ef.
    const sig = 'gtD7fGUOv8fwNfBb0jXxUJR4QQAAabVVloZaXZxmCu1VShIqmArIntn9oX98WHgCtzC1uwB5FXZPf7stg7NvlE3LaruSrjLnonWKTn9UGKzE';
    const want = {
      'n': {'ZdZIqFPQK-Ty8wId': 'jUBkitDsWYkjb5', '4GMrWHyKI5cEvhDO': 'dPtWcrVVHLVrYa'},
      'sig': {sig: '7fGUOv8fwNfBb0jXxUJR4QQAAabVVloZaXGxmCu1VShIqmArIntn9oX98WHgCtzC1uwB5FXZPf7stg7NvlE3LaruSrjLnonWKTn9UZ'},
    };
    final got = await platform.ytdlpSolve({
      'player_url': 'https://www.youtube.com/s/player/32ecd6ef/player_es6_tcl.vflset/en_US/base.js',
      'n': want['n']!.keys.toList(),
      'sig': [sig],
    });
    print('LAB puzzles: ${got['runtime']} in ${got['seconds']} s, n ${got['n']}, sig ok: ${'${got['sig']}' == '${want['sig']}'}');
    expect(got['runtime'], 'javascriptcore');
    expect(got['n'], want['n']);
    expect(got['sig'], want['sig']);
  }, timeout: const Timeout(Duration(minutes: 10)));

  testWidgets('MDM\'s converter through the bridge', (tester) async {
    // A small piece of a real stream, converted the way finished downloads are.
    final dir = await Directory.systemTemp.createTemp('lab');
    final ts = File('${dir.path}/piece.ts');
    final client = HttpClient();
    final master = await fetchHlsPlaylist(client, Uri.parse('https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8'), const {});
    final media = await fetchHlsPlaylist(client, (master as HlsMaster).variants.first.uri, const {}) as HlsMedia;
    final response = await (await client.getUrl(media.segments.first.uri)).close();
    await response.pipe(ts.openWrite());
    client.close();
    final out = '${dir.path}/piece.mp4';
    await platform.remux(ts.path, out);
    print('LAB remux: ${await ts.length()} bytes of TS -> ${await File(out).length()} bytes of MP4');
    expect(await File(out).length(), greaterThan(1000));
  });
}
