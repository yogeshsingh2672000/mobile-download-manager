import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../engine/errors.dart';
import 'aes.dart';
import 'repair.dart';

// HLS streams, ported from CDM (crates/media/src/hls.rs, download.rs): reading
// playlists, then downloading the pieces several at a time, decrypting AES-128
// and repairing pieces disguised as pictures, into one file in order.

/// One quality of a stream (a line of a master playlist).
class HlsVariant {
  const HlsVariant({
    required this.uri,
    required this.bandwidth,
    this.averageBandwidth,
    this.width,
    this.height,
    this.codecs,
    this.audioGroup,
  });

  final Uri uri;

  /// Bits per second: the peak, and the average when the playlist gives it.
  final int bandwidth;
  final int? averageBandwidth;
  final int? width;
  final int? height;
  final String? codecs;
  final String? audioGroup;
}

/// A separate sound track offered by a master playlist.
class HlsAudio {
  const HlsAudio({required this.uri, required this.groupId, this.name, this.language, this.isDefault = false});

  final Uri uri;
  final String groupId;
  final String? name;
  final String? language;
  final bool isDefault;
}

class HlsKey {
  const HlsKey({required this.uri, this.iv});

  final Uri uri;

  /// Null: the piece's sequence number is the IV.
  final Uint8List? iv;
}

class HlsSegment {
  const HlsSegment({
    required this.uri,
    required this.duration,
    required this.sequence,
    this.key,
    this.range,
  });

  final Uri uri;
  final double duration;
  final int sequence;
  final HlsKey? key;

  /// Byte range (offset, length) for pieces that are parts of one file.
  final (int, int)? range;
}

sealed class HlsPlaylist {
  const HlsPlaylist();

  /// Reads playlist [text] fetched from [base]. Throws [FormatException] for
  /// anything that isn't an HLS playlist.
  static HlsPlaylist parse(String text, Uri base) {
    final lines = const LineSplitter().convert(text.replaceFirst('\uFEFF', '')).map((l) => l.trim()).toList();
    if (lines.isEmpty || !lines.first.startsWith('#EXTM3U')) {
      throw const FormatException('Not an HLS playlist');
    }
    if (lines.any((l) => l.startsWith('#EXT-X-STREAM-INF'))) {
      return _parseMaster(lines, base);
    }
    return _parseMedia(lines, base);
  }
}

class HlsMaster extends HlsPlaylist {
  const HlsMaster(this.variants, this.audio);

  final List<HlsVariant> variants;
  final List<HlsAudio> audio;

  /// The sound track a variant plays with, when it is separate.
  HlsAudio? audioFor(HlsVariant v) {
    final group = audio.where((a) => a.groupId == v.audioGroup).toList();
    if (group.isEmpty) {
      return null;
    }
    return group.firstWhere((a) => a.isDefault, orElse: () => group.first);
  }
}

class HlsMedia extends HlsPlaylist {
  const HlsMedia({required this.segments, required this.ended, this.init, this.initRange, this.drm = false});

  final List<HlsSegment> segments;
  final bool ended;

  /// The init section of fragmented-MP4 streams (EXT-X-MAP).
  final Uri? init;
  final (int, int)? initRange;

  /// Protected with DRM (SAMPLE-AES, FairPlay, Widevine…): can't be downloaded.
  final bool drm;

  double get duration => segments.fold(0, (sum, s) => sum + s.duration);
}

final _attribute = RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)');

Map<String, String> _attributes(String line) {
  final body = line.substring(line.indexOf(':') + 1);
  return {
    for (final m in _attribute.allMatches(body))
      m.group(1)!: m.group(2)!.startsWith('"') ? m.group(2)!.substring(1, m.group(2)!.length - 1) : m.group(2)!,
  };
}

HlsMaster _parseMaster(List<String> lines, Uri base) {
  final variants = <HlsVariant>[];
  final audio = <HlsAudio>[];
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (line.startsWith('#EXT-X-MEDIA:')) {
      final a = _attributes(line);
      if (a['TYPE'] == 'AUDIO' && a['URI'] != null) {
        audio.add(HlsAudio(
          uri: base.resolve(a['URI']!),
          groupId: a['GROUP-ID'] ?? '',
          name: a['NAME'],
          language: a['LANGUAGE'],
          isDefault: a['DEFAULT'] == 'YES',
        ));
      }
    } else if (line.startsWith('#EXT-X-STREAM-INF:')) {
      final a = _attributes(line);
      var j = i + 1;
      while (j < lines.length && (lines[j].isEmpty || lines[j].startsWith('#'))) {
        j++;
      }
      if (j >= lines.length) {
        break;
      }
      final res = (a['RESOLUTION'] ?? '').split('x');
      variants.add(HlsVariant(
        uri: base.resolve(lines[j]),
        bandwidth: int.tryParse(a['BANDWIDTH'] ?? '') ?? 0,
        averageBandwidth: int.tryParse(a['AVERAGE-BANDWIDTH'] ?? ''),
        width: res.length == 2 ? int.tryParse(res[0]) : null,
        height: res.length == 2 ? int.tryParse(res[1]) : null,
        codecs: a['CODECS'],
        audioGroup: a['AUDIO'],
      ));
      i = j;
    }
  }
  return HlsMaster(variants, audio);
}

(int, int)? _range(String spec, int next) {
  final parts = spec.split('@');
  final length = int.tryParse(parts[0].trim());
  if (length == null) {
    return null;
  }
  final offset = parts.length > 1 ? int.tryParse(parts[1].trim()) ?? next : next;
  return (offset, length);
}

HlsMedia _parseMedia(List<String> lines, Uri base) {
  final segments = <HlsSegment>[];
  var sequence = 0;
  var duration = 0.0;
  HlsKey? key;
  (int, int)? range;
  var nextOffset = 0;
  Uri? init;
  (int, int)? initRange;
  var drm = false;
  var ended = false;
  for (final line in lines) {
    if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
      sequence = int.tryParse(line.split(':')[1]) ?? 0;
    } else if (line.startsWith('#EXTINF:')) {
      duration = double.tryParse(line.substring(8).split(',').first) ?? 0;
    } else if (line.startsWith('#EXT-X-BYTERANGE:')) {
      range = _range(line.substring(17), nextOffset);
    } else if (line.startsWith('#EXT-X-KEY:')) {
      final a = _attributes(line);
      final method = a['METHOD'] ?? 'NONE';
      final format = a['KEYFORMAT'];
      if (method == 'NONE') {
        key = null;
      } else if (method == 'AES-128' && (format == null || format == 'identity') && a['URI'] != null) {
        final ivHex = a['IV'];
        Uint8List? iv;
        if (ivHex != null) {
          final hex = ivHex.replaceFirst(RegExp('^0[xX]'), '').padLeft(32, '0');
          iv = Uint8List.fromList([for (var i = 0; i < 32; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
        }
        key = HlsKey(uri: base.resolve(a['URI']!), iv: iv);
      } else {
        drm = true;
      }
    } else if (line.startsWith('#EXT-X-MAP:')) {
      final a = _attributes(line);
      if (a['URI'] != null) {
        init = base.resolve(a['URI']!);
        initRange = a['BYTERANGE'] == null ? null : _range(a['BYTERANGE']!, 0);
      }
    } else if (line.startsWith('#EXT-X-ENDLIST')) {
      ended = true;
    } else if (line.isNotEmpty && !line.startsWith('#')) {
      segments.add(HlsSegment(uri: base.resolve(line), duration: duration, sequence: sequence, key: key, range: range));
      if (range != null) {
        nextOffset = range.$1 + range.$2;
      }
      sequence++;
      duration = 0;
      range = null;
    }
  }
  return HlsMedia(segments: segments, ended: ended, init: init, initRange: initRange, drm: drm);
}

/// Fetches a playlist with the page's headers and reads it.
Future<HlsPlaylist> fetchHlsPlaylist(HttpClient client, Uri url, Map<String, String> headers) async {
  final body = await _get(client, url, headers, null);
  return HlsPlaylist.parse(utf8.decode(body, allowMalformed: true), url);
}

Future<Uint8List> _get(HttpClient client, Uri url, Map<String, String> headers, (int, int)? range) async {
  try {
    final request = await client.getUrl(url);
    headers.forEach((k, v) {
      try {
        request.headers.set(k, v);
      } on FormatException {
        // Skip headers the HTTP library won't send.
      }
    });
    if (!headers.keys.any((k) => k.toLowerCase() == 'user-agent')) {
      request.headers.set(HttpHeaders.userAgentHeader, 'Mozilla/5.0 (compatible; MDM/1.0)');
    }
    if (range != null) {
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=${range.$1}-${range.$1 + range.$2 - 1}');
    }
    final response = await request.close().timeout(const Duration(seconds: 30));
    if (response.statusCode >= 400) {
      await response.listen(null).cancel();
      throw EngineError.http(response.statusCode);
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 60))) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  } on EngineError {
    rethrow;
  } on TimeoutException {
    throw const EngineError.timeout();
  } on IOException catch (e) {
    throw EngineError.network('$e');
  }
}

/// Progress of an [HlsDownload].
class HlsProgress {
  const HlsProgress({required this.done, required this.total, required this.bytes});

  final int done;
  final int total;
  final int bytes;
}

/// Decrypts AES-128-CBC without removing padding; null when it can't.
typedef AesDecryptor = Future<Uint8List?> Function(Uint8List data, Uint8List key, Uint8List iv);

/// Downloads one media playlist's pieces into [outputPath], several at a time,
/// writing them in order. Resumes after [doneSegments] pieces / [doneBytes] bytes.
class HlsDownload {
  HlsDownload({
    required this.client,
    required this.playlist,
    required this.headers,
    required this.outputPath,
    this.doneSegments = 0,
    this.doneBytes = 0,
    this.connections = 8,
    this.decryptor,
    this.onProgress,
    this.onLog,
    this.onPlaylist,
    Map<int, String>? prefetched,
  }) : prefetched = prefetched ?? {};

  final HttpClient client;
  final Uri playlist;
  final Map<String, String> headers;
  final String outputPath;
  int doneSegments;
  int doneBytes;

  /// Pieces requested at the same time.
  final int connections;

  /// The phone's own AES (much faster than Dart's); Dart decrypts when null.
  final AesDecryptor? decryptor;

  /// Called after each piece is written (also the moment to save progress).
  final void Function(HlsProgress progress)? onProgress;
  final void Function(String message)? onLog;

  /// The pieces' list, once read (iPhone: to hand pieces to iOS when MDM leaves).
  final void Function(HlsMedia media)? onPlaylist;

  /// Pieces already fetched (iPhone: by iOS while MDM was away), by number.
  /// Each file is used in place of the download and deleted once written.
  final Map<int, String> prefetched;

  bool _stopped = false;
  final Map<Uri, Future<Uint8List>> _keys = {};
  final Map<Uri, Aes128Cbc> _ciphers = {};
  bool _nativeFailed = false;

  /// Most bytes of finished pieces held in memory, waiting for their turn.
  static const int _maxWaiting = 64 << 20;
  final RepairHint _hint = RepairHint();

  void stop() => _stopped = true;

  /// Downloads everything not done yet. Returns false when stopped.
  Future<bool> run() async {
    final parsed = await fetchHlsPlaylist(client, playlist, headers);
    if (parsed is! HlsMedia) {
      throw const EngineError(EngineErrorKind.media, 'Expected one quality of the stream, got the list of qualities.');
    }
    if (parsed.drm) {
      throw const EngineError(EngineErrorKind.media, 'This stream is protected (DRM), so it cannot be downloaded.');
    }
    final segments = parsed.segments;
    if (segments.isEmpty) {
      throw const EngineError(EngineErrorKind.media, 'The stream has no pieces.');
    }
    onPlaylist?.call(parsed);
    final file = File(outputPath);
    await file.parent.create(recursive: true);
    final out = await file.open(mode: doneSegments == 0 ? FileMode.write : FileMode.append);
    var repaired = 0;
    try {
      if (doneSegments == 0) {
        doneBytes = 0;
        if (parsed.init != null) {
          final init = await _withRetries(() => _get(client, parsed.init!, headers, parsed.initRange));
          await out.writeFrom(init);
          doneBytes += init.length;
        }
      } else {
        await out.truncate(doneBytes);
        await out.setPosition(doneBytes);
      }

      // [connections] requests at a time; finished pieces wait for their turn
      // to be written in order, so one slow piece doesn't hold up the others
      // (up to [ahead] pieces, and [_maxWaiting] bytes, past the one being written).
      final pending = <int, Future<Uint8List>>{};
      final ahead = connections * 3;
      var next = doneSegments;
      var inFlight = 0;
      var waiting = 0;
      var open = true;
      void fill() {
        while (open &&
            !_stopped &&
            inFlight < connections &&
            next < segments.length &&
            next - doneSegments < ahead &&
            waiting < _maxWaiting) {
          final index = next++;
          inFlight++;
          final piece = _withRetries(() => _piece(segments[index], prefetched[index]));
          // Held until its turn: an error now must not count as unhandled.
          piece.ignore();
          piece.then((data) => waiting += data.length).whenComplete(() {
            inFlight--;
            fill();
          }).ignore();
          pending[index] = piece;
        }
      }

      fill();
      try {
        while (doneSegments < segments.length) {
          if (_stopped) {
            return false;
          }
          final data = await pending.remove(doneSegments)!;
          waiting -= data.length;
          final fixed = fixPiece(data, _hint);
          if (fixed != null) {
            repaired++;
          }
          final piece = fixed ?? data;
          await out.writeFrom(piece);
          doneBytes += piece.length;
          final saved = prefetched.remove(doneSegments);
          if (saved != null) {
            await _deleteQuietly(saved);
          }
          doneSegments++;
          fill();
          onProgress?.call(HlsProgress(done: doneSegments, total: segments.length, bytes: doneBytes));
        }
      } finally {
        // Stopped or failed: start nothing new.
        open = false;
      }
      if (repaired > 0) {
        onLog?.call('Repaired $repaired disguised or scrambled pieces.');
      }
      return true;
    } finally {
      await out.flush();
      await out.close();
    }
  }

  Future<Uint8List> _piece(HlsSegment s, String? saved) async {
    Uint8List? data;
    if (saved != null) {
      try {
        data = await File(saved).readAsBytes();
      } on FileSystemException {
        // Gone: download it instead.
      }
    }
    data ??= await _get(client, s.uri, headers, s.range);
    final key = s.key;
    if (key == null) {
      return data;
    }
    final keyBytes = await _key(key.uri);
    if (keyBytes.length != 16) {
      throw const EngineError(EngineErrorKind.media, 'The stream\'s key is not a valid AES-128 key.');
    }
    if (data.length % 16 != 0) {
      throw const EngineError(EngineErrorKind.media, 'An encrypted piece has a broken length.');
    }
    final iv = key.iv ?? _sequenceIv(s.sequence);
    Uint8List? plain;
    final native = decryptor;
    if (native != null && !_nativeFailed) {
      try {
        plain = await native(data, keyBytes, iv);
      } catch (_) {
        // Decrypt in Dart instead (below).
      }
      if (plain == null) {
        _nativeFailed = true;
        onLog?.call('The phone could not decrypt the stream; MDM decrypts it itself (slower).');
      }
    }
    plain ??= (_ciphers[key.uri] ??= Aes128Cbc(keyBytes)).decrypt(data, iv);
    return _unpad(plain);
  }

  static Future<void> _deleteQuietly(String path) async {
    try {
      await File(path).delete();
    } on FileSystemException {
      // Already gone.
    }
  }

  /// The stream's key, fetched once however many pieces ask at the same time.
  Future<Uint8List> _key(Uri uri) {
    final fetch = _keys[uri] ??= _get(client, uri, headers, null);
    // A failed fetch is not remembered: the piece's retry asks again.
    fetch.catchError((Object _) {
      if (identical(_keys[uri], fetch)) {
        _keys.remove(uri);
      }
      return Uint8List(0);
    }).ignore();
    return fetch;
  }

  static Uint8List _sequenceIv(int sequence) {
    final iv = Uint8List(16);
    var v = sequence;
    for (var i = 15; i >= 8 && v > 0; i--) {
      iv[i] = v & 0xFF;
      v >>= 8;
    }
    return iv;
  }

  /// Removes PKCS#7 padding when it is valid (some packagers pad differently).
  static Uint8List _unpad(Uint8List out) {
    if (out.isNotEmpty) {
      final pad = out.last;
      if (pad >= 1 && pad <= 16 && out.length >= pad && out.sublist(out.length - pad).every((b) => b == pad)) {
        return Uint8List.sublistView(out, 0, out.length - pad);
      }
    }
    return out;
  }

  Future<Uint8List> _withRetries(Future<Uint8List> Function() fetch) async {
    for (var attempt = 1;; attempt++) {
      try {
        return await fetch();
      } on EngineError catch (e) {
        final fatal = e.kind == EngineErrorKind.notFound || e.kind == EngineErrorKind.linkExpired ||
            e.kind == EngineErrorKind.media || e.kind == EngineErrorKind.authRequired;
        if (fatal || attempt >= 6 || _stopped) {
          rethrow;
        }
        final wait = Duration(milliseconds: 500 * math.pow(2, attempt - 1).toInt());
        onLog?.call('${e.message} Retrying a piece in ${wait.inSeconds} s.');
        await Future<void>.delayed(wait);
      }
    }
  }
}
