import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mdm/src/engine/engine.dart';
import 'package:mdm/src/engine/names.dart';

import 'support/test_server.dart';

void main() {
  late TestServer server;
  late Directory dir;
  late DownloadEngine engine;

  setUpAll(() async {
    HttpOverrides.global = null; // real sockets, even under the Flutter test binding
    server = await TestServer.start();
  });

  tearDownAll(() => server.close());

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('mdm_engine_');
    engine = DownloadEngine(
      config: const EngineConfig(
        minSegmentSize: 64 * 1024,
        checkpointInterval: Duration(milliseconds: 200),
        retryDelay: Duration(milliseconds: 50),
      ),
    );
  });

  tearDown(() async {
    engine.close();
    await dir.delete(recursive: true);
  });

  Future<void> expectSameBytes(DownloadOutcome outcome) async {
    if (outcome is DownloadFailed) {
      fail('download failed: ${outcome.error}');
    }
    expect(outcome, isA<DownloadCompleted>());
    final done = outcome as DownloadCompleted;
    expect(await File(done.path).readAsBytes(), server.data);
    expect(dir.listSync().where((f) => f.path.endsWith('.$partExtension')), isEmpty);
  }

  test('several connections download the exact bytes', () async {
    final task = engine.start(DownloadRequest(url: server.url('/file.bin?slow=1'), dir: dir.path, maxConnections: 6));
    await expectSameBytes(await task.done);
    expect(server.maxConcurrent('/file.bin'), greaterThan(1));
  });

  test('pause and resume give the exact bytes (with a speed limit)', () async {
    final request = DownloadRequest(
      url: server.url('/file.bin?slow=1'),
      dir: dir.path,
      maxConnections: 4,
      speedLimit: 2 * 1024 * 1024,
    );
    final task = engine.start(request);
    task.events.listen((e) {
      if (e is DownloadProgressed && e.progress.downloaded > 512 * 1024) {
        task.pause();
      }
    });
    final paused = await task.done;
    expect(paused, isA<DownloadPaused>());
    final checkpoint = (paused as DownloadPaused).checkpoint!;
    expect(checkpoint.downloaded, greaterThan(0));
    expect(checkpoint.downloaded, lessThan(server.data.length));

    final resumed = engine.start(request, resume: checkpoint);
    await expectSameBytes(await resumed.done);
  });

  test('size-capped requests continue piece by piece (YouTube style)', () async {
    final task = engine.start(DownloadRequest(
      url: server.url('/file.bin'),
      dir: dir.path,
      maxConnections: 3,
      maxRequest: 256 * 1024,
    ));
    await expectSameBytes(await task.done);
  });

  test('a server without range support falls back to one connection', () async {
    final task = engine.start(DownloadRequest(url: server.url('/norange.bin?slow=1'), dir: dir.path));
    await expectSameBytes(await task.done);
    expect(server.maxConcurrent('/norange.bin'), 1);
  });

  test('file names come from the server, made safe', () {
    expect(fileNameFromContentDisposition('attachment; filename="a b.zip"'), 'a b.zip');
    expect(
      fileNameFromContentDisposition("attachment; filename=\"x.bin\"; filename*=UTF-8''%E0%A4%B9%E0%A4%BF.pdf"),
      'हि.pdf',
    );
    final url = Uri.parse('https://x.com/download');
    expect(resolveFileName(finalUrl: url, originalUrl: url, contentType: 'video/mp4'), 'download.mp4');
    expect(
      resolveFileName(contentDisposition: 'attachment; filename="../../evil.apk"', finalUrl: url, originalUrl: url),
      'evil.apk',
    );
    expect(sanitizeFileName('a<b>c:d?.mp4'), 'a_b_c_d_.mp4');
  });
}
