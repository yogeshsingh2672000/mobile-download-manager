import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mdm/src/media/aes.dart';
import 'package:mdm/src/media/hls.dart';
import 'package:mdm/src/media/hls_choices.dart';
import 'package:mdm/src/media/repair.dart';
import 'package:pointycastle/export.dart';

/// MPEG-TS like a real piece: a PAT padded with 0xFF, then one stream with running counters.
Uint8List realTs(int packets, int seed) {
  const pat = [0x47, 0x40, 0x00, 0x10, 0x00, 0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xF0, 0x00, 0x2A, 0xB1, 0x04, 0xB2];
  final v = BytesBuilder();
  for (var i = 0; i < packets; i++) {
    final p = Uint8List(188)..fillRange(0, 188, 0xFF);
    if (i == 0) {
      p.setRange(0, pat.length, pat);
    } else {
      p.setRange(0, 4, [0x47, 0x01, 0x00, 0x10 | ((i - 1) & 0x0F)]);
      for (var j = 4; j < 188; j++) {
        p[j] = ((i * 7919 + j * 104729 + seed * 31) % 251);
      }
    }
    v.add(p);
  }
  return v.takeBytes();
}

Uint8List xor(Uint8List d, List<int> k) => Uint8List.fromList([for (var i = 0; i < d.length; i++) d[i] ^ k[i % k.length]]);

const png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

Uint8List aes(Uint8List plain, Uint8List key, Uint8List iv) {
  final cipher = PaddedBlockCipherImpl(PKCS7Padding(), CBCBlockCipher(AESEngine()))
    ..init(true, PaddedBlockCipherParameters(ParametersWithIV(KeyParameter(key), iv), null));
  return cipher.process(plain);
}

void main() {
  test('the fast AES-128-CBC decrypts like the reference library', () {
    for (var seed = 0; seed < 20; seed++) {
      final key = Uint8List.fromList([for (var i = 0; i < 16; i++) (seed * 37 + i * 11) & 0xFF]);
      final iv = Uint8List.fromList([for (var i = 0; i < 16; i++) (seed * 5 + i * 3) & 0xFF]);
      final plain = realTs(1 + seed * 3, seed);
      final encrypted = aes(plain, key, iv);
      final decrypted = Aes128Cbc(key).decrypt(encrypted, iv);
      // The reference added PKCS#7 padding; the rest must match exactly.
      expect(decrypted.sublist(0, plain.length), plain);
      expect(decrypted.sublist(plain.length).every((b) => b == decrypted.length - plain.length), isTrue);
    }
  });

  test('pieces disguised as pictures and XOR-scrambled are repaired', () {
    final ts = realTs(60, 1);
    final key16 = [for (var i = 0; i < 16; i++) (i * 37 + 11) & 0xFF];
    final hint = RepairHint();
    expect(fixPiece(Uint8List.fromList([...png, ...xor(ts, key16)]), hint), ts);
    expect(hint.pattern, key16);
    expect(fixPiece(Uint8List.fromList([...'RIFF'.codeUnits, 0, 0, 0, 0, ...'WEBP'.codeUnits, ...ts]), hint), ts);
    expect(fixPiece(ts, hint), isNull); // fine pieces are left alone
    final noise = Uint8List.fromList([for (var i = 0; i < 20000; i++) ((i * 2654435761) >> 13) & 0xFF]);
    expect(fixPiece(noise, RepairHint()), isNull);
  });

  test('a protected stream (Referer, .txt playlist, AES-128, disguised pieces) downloads exactly', () async {
    HttpOverrides.global = null;
    final key = Uint8List.fromList(List.generate(16, (i) => i * 7 + 3));
    final scramble = [for (var i = 0; i < 16; i++) (i * 91) ^ 0x5A];
    final pieces = [for (var i = 0; i < 6; i++) realTs(60, i)];
    Uint8List served(int i) {
      // The site disguises (some also scramble) each piece, then encrypts it.
      final disguised = switch (i % 3) {
        0 => pieces[i],
        1 => Uint8List.fromList([...png, ...pieces[i]]),
        _ => Uint8List.fromList([...png, ...xor(pieces[i], scramble)]),
      };
      final iv = Uint8List(16)..[15] = i; // the sequence number, as HLS says
      return aes(disguised, key, iv);
    }

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final refererSeen = <String>[];
    server.listen((req) async {
      final referer = req.headers.value('referer') ?? '';
      refererSeen.add(referer);
      final res = req.response;
      if (referer != 'http://player.example/embed') {
        res.statusCode = 403;
        await res.close();
        return;
      }
      final path = req.uri.path;
      if (path == '/master.txt') {
        res.write('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360\nlow.txt\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720\nhigh.txt\n');
      } else if (path == '/high.txt' || path == '/low.txt') {
        res.write('#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-KEY:METHOD=AES-128,URI="/key.bin"\n');
        for (var i = 0; i < pieces.length; i++) {
          res.write('#EXTINF:4.0,\n/img/$i.png\n');
        }
        res.write('#EXT-X-ENDLIST\n');
      } else if (path == '/key.bin') {
        res.add(key);
      } else if (path.startsWith('/img/')) {
        res.add(served(int.parse(path.substring(5).split('.').first)));
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });
    final dir = await Directory.systemTemp.createTemp('mdm_hls_');
    final client = HttpClient();
    try {
      const headers = {'Referer': 'http://player.example/embed'};
      final master = 'http://127.0.0.1:${server.port}/master.txt';
      final (info, choices) = await inspectHls(master, headers, title: 'Episode 1');
      expect(choices.map((c) => c.label), ['720p', '360p']);
      expect(info.duration, 24);

      final out = '${dir.path}${Platform.pathSeparator}video.ts';
      final done = await HlsDownload(
        client: client,
        playlist: Uri.parse(choices.first.video!.url),
        headers: headers,
        outputPath: out,
      ).run();
      expect(done, isTrue);
      expect(await File(out).readAsBytes(), [for (final p in pieces) ...p]);
      expect(refererSeen.every((r) => r == 'http://player.example/embed'), isTrue);
    } finally {
      client.close(force: true);
      await server.close(force: true);
      await dir.delete(recursive: true);
    }
  });
}
