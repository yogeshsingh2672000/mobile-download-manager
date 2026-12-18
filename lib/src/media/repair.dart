import 'dart:typed_data';

// Stream pieces disguised as pictures, ported from CDM (crates/media/src/repair.rs).
//
// Some hosts put an image (or other junk) in front of the real MPEG-TS or MP4
// data so the pieces look like .png/.jpg files. Players skip it; so does MDM, by
// finding where the media really starts.
//
// Some go further and scramble the media behind the picture header with a
// repeating XOR pattern that their own player undoes. MPEG-TS is regular enough
// (a sync byte every 188 bytes, padding of 0xFF, a few stream ids with running
// counters) that the pattern can be worked out from the piece itself, so no
// site's pattern is built in.

const int _search = 64 * 1024;
const int _tsPacket = 188;
const int _checkPackets = 48;
const List<String> _boxes = ['ftyp', 'styp', 'moof', 'sidx', 'mdat', 'moov', 'free', 'emsg', 'prft', 'skip'];

bool _tsAt(Uint8List d, int i) =>
    d.length > i + 2 * _tsPacket && d[i] == 0x47 && d[i + _tsPacket] == 0x47 && d[i + 2 * _tsPacket] == 0x47;

bool _startsWith(Uint8List d, List<int> prefix, [int at = 0]) {
  if (d.length < at + prefix.length) {
    return false;
  }
  for (var i = 0; i < prefix.length; i++) {
    if (d[at + i] != prefix[i]) {
      return false;
    }
  }
  return true;
}

/// An MP4 box with a known type and a size that fits starts at [i].
bool _boxAt(Uint8List d, int i) {
  if (d.length < i + 8) {
    return false;
  }
  final type = String.fromCharCodes(d.sublist(i + 4, i + 8));
  if (!_boxes.contains(type)) {
    return false;
  }
  final size = (d[i] << 24) | (d[i + 1] << 16) | (d[i + 2] << 8) | d[i + 3];
  return size == 1 || (size >= 8 && size <= d.length - i);
}

/// Data that already starts like media (or like a format MDM leaves alone).
bool _plainStart(Uint8List d) =>
    _tsAt(d, 0) ||
    (d[0] == 0x47 && d.length <= 3 * _tsPacket) ||
    _boxAt(d, 0) ||
    _startsWith(d, 'ID3'.codeUnits) ||
    (d.length >= 2 && d[0] == 0xFF && d[1] & 0xF6 == 0xF0) || // AAC (ADTS)
    _startsWith(d, 'WEBVTT'.codeUnits) ||
    _startsWith(d, [0xEF, 0xBB, 0xBF, ...'WEBVTT'.codeUnits]);

/// Bytes to drop from the front of a piece (0 when it is fine as it is, or when
/// no media start can be found).
int junkPrefix(Uint8List d) {
  if (d.isEmpty || _plainStart(d)) {
    return 0;
  }
  final end = d.length < _search ? d.length : _search;
  for (var i = 1; i < end; i++) {
    if (_tsAt(d, i) || _boxAt(d, i)) {
      return i;
    }
  }
  return 0;
}

/// Data that starts like a media file a stream can carry (after [junkPrefix]).
/// Decrypting with a wrong key gives noise, which this tells apart.
bool looksLikeMedia(Uint8List d) {
  if (d.length < 4) {
    return true; // too little to judge
  }
  return _plainStart(d) ||
      (d[0] == 0xFF && d[1] & 0xE0 == 0xE0) || // MPEG audio frame
      _startsWith(d, [0x0B, 0x77]) || // AC-3 / E-AC-3
      _startsWith(d, [0x1A, 0x45, 0xDF, 0xA3]) || // WebM / Matroska
      _startsWith(d, [0, 0, 0, 1]) || // H.264 / HEVC stream
      _startsWith(d, [0, 0, 1, 0xBA]) || // MPEG program stream
      _startsWith(d, 'fLaC'.codeUnits) ||
      _startsWith(d, 'OggS'.codeUnits);
}

/// The picture header in front of a disguised piece: the 8-byte PNG signature
/// or a 12-byte RIFF....WEBP header (what players that disguise pieces strip).
int _imageHeader(Uint8List d) {
  if (_startsWith(d, [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) {
    return 8;
  }
  if (d.length >= 12 && _startsWith(d, 'RIFF'.codeUnits) && _startsWith(d, 'WEBP'.codeUnits, 8)) {
    return 12;
  }
  return 0;
}

/// Remembers the XOR pattern of a stream once found (every piece shares it).
class RepairHint {
  Uint8List? pattern;
}

/// A piece that isn't media as it came, made playable: junk in front dropped,
/// or a picture header dropped and the scrambling undone. Null when it is fine
/// as it is (or nothing helps).
Uint8List? fixPiece(Uint8List d, RepairHint hint) {
  if (d.isEmpty || looksLikeMedia(d)) {
    return null;
  }
  final junk = junkPrefix(d);
  if (junk > 0 && looksLikeMedia(Uint8List.sublistView(d, junk))) {
    return Uint8List.fromList(Uint8List.sublistView(d, junk));
  }
  final body = Uint8List.sublistView(d, _imageHeader(d));
  if (body.length != d.length && looksLikeMedia(body)) {
    return Uint8List.fromList(body);
  }
  final known = hint.pattern;
  final pattern = (known != null && _tsValid(body, known)) ? known : _findXor(body);
  if (pattern == null) {
    return null;
  }
  hint.pattern = pattern;
  final out = Uint8List(body.length);
  for (var i = 0; i < body.length; i++) {
    out[i] = body[i] ^ pattern[i % pattern.length];
  }
  return out;
}

/// MPEG-TS once [pattern] is undone: sync bytes in place, few stream ids, and
/// running continuity counters. Together these check every byte of the pattern.
bool _tsValid(Uint8List body, Uint8List pattern) {
  final packets = body.length ~/ _tsPacket;
  final n = packets < _checkPackets ? packets : _checkPackets;
  if (n < 8 || pattern.isEmpty) {
    return false;
  }
  int at(int i) => body[i] ^ pattern[i % pattern.length];
  final last = <int, int>{};
  var breaks = 0;
  for (var p = 0; p < n; p++) {
    final o = p * _tsPacket;
    if (at(o) != 0x47) {
      return false;
    }
    final pid = ((at(o + 1) & 0x1F) << 8) | at(o + 2);
    final flags = at(o + 3);
    if (flags & 0xC0 != 0) {
      return false; // scrambled at the TS level: not what MDM undoes
    }
    final cc = flags & 0x0F;
    if (pid != 0x1FFF && flags & 0x10 != 0) {
      final prev = last[pid];
      if (prev != null && (prev + 1) & 0x0F != cc) {
        breaks++;
      }
      last[pid] = cc;
    }
    if (last.length > 8) {
      return false;
    }
  }
  return breaks * 8 <= n;
}

/// Works out a repeating XOR pattern (16 or 32 bytes) that turns [body] into
/// MPEG-TS: the padding (0xFF) of its first packets gives it away.
Uint8List? _findXor(Uint8List body) {
  for (final period in [16, 32]) {
    // The padding of the first packet (a PAT) or the second (a PMT), assumed 0xFF.
    for (final start in [24, 64, _tsPacket + 100, _tsPacket + 140]) {
      if (body.length < start + period) {
        continue;
      }
      final k = Uint8List(period);
      for (var i = start; i < start + period; i++) {
        k[i % period] = body[i] ^ 0xFF;
      }
      if (_tsValid(body, k)) {
        return k;
      }
    }
  }
  return null;
}
