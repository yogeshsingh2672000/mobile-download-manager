import 'package:flutter_test/flutter_test.dart';
import 'package:mdm/src/media/media_info.dart';
import 'package:mdm/src/media/quality.dart';

MediaFormat f(String id, String ext, {int? height, String vcodec = 'none', String acodec = 'none', double kbps = 100}) =>
    MediaFormat(
      formatId: id,
      ext: ext,
      url: 'https://example.com/$id',
      protocol: 'https',
      height: height,
      vcodec: vcodec,
      acodec: acodec,
      bitrate: kbps,
      audioBitrate: vcodec == 'none' ? kbps : null,
    );

void main() {
  final info = MediaInfo(id: 'x', title: 'Test', pageUrl: 'https://example.com', duration: 60, formats: [
    f('vp9-1080', 'webm', height: 1080, vcodec: 'vp9', kbps: 2000),
    f('avc-1080', 'mp4', height: 1080, vcodec: 'avc1.640028', kbps: 3000),
    f('vp9-1440', 'webm', height: 1440, vcodec: 'vp9', kbps: 5000),
    f('opus', 'webm', acodec: 'opus', kbps: 160),
    f('aac', 'm4a', acodec: 'mp4a.40.2', kbps: 128),
  ]);

  test('Android: best phone-friendly codec per resolution, matching sound, MP3 offered', () {
    final choices = qualityChoices(info);
    expect(choices.map((c) => c.label), ['2K', '1080p', 'Audio', 'Audio']);
    final p1080 = choices[1];
    expect(p1080.video!.formatId, 'avc-1080');
    expect(p1080.audio!.formatId, 'aac');
    expect(p1080.container, 'mp4');
    expect(choices.last.toMp3, isTrue);
  });

  test('iPhone: only what AVFoundation can join, no MP3', () {
    final choices = qualityChoices(info, appleOnly: true, mp3: false);
    expect(choices.map((c) => c.label), ['1080p', 'Audio']);
    expect(choices.first.video!.formatId, 'avc-1080');
    expect(choices.any((c) => c.toMp3), isFalse);
  });
}
