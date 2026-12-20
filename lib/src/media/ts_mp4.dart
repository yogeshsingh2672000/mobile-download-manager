import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Rewrites MPEG-TS (what most HLS streams are made of) as an MP4, without
/// re-encoding: H.264 video with AAC or MP3 sound. The iPhone has no FFmpeg,
/// and its players and Photos don't open .ts files.
///
/// [inputs] is one file with video and sound, or a video file followed by a
/// sound file (streams whose sound comes separately). Throws a
/// [FormatException] for what it can't rewrite (HEVC or AC-3 in TS, no video
/// and no sound found).
Future<void> tsToMp4(List<String> inputs, String output) async {
  if (inputs.isEmpty) {
    throw const FormatException('No input');
  }
  final out = await File(output).open(mode: FileMode.write);
  try {
    final writer = _Mp4Writer(out);
    await writer.start();
    _Track? video;
    _Track? audio;
    for (var i = 0; i < inputs.length; i++) {
      // With a separate sound file, the sound comes only from it (the
      // language the user chose), not from the video file.
      final demuxer = _TsDemuxer(writer, takeVideo: video == null, takeAudio: inputs.length == 1 || i > 0);
      await demuxer.readFile(inputs[i]);
      video ??= demuxer.video;
      audio ??= demuxer.audio;
    }
    if (inputs.length > 1 && (audio == null || audio.samples == 0)) {
      throw const FormatException('No sound found in the separate sound stream');
    }
    final tracks = [
      if (video != null && video.samples > 0) video,
      if (audio != null && audio.samples > 0) audio,
    ];
    if (tracks.isEmpty) {
      throw const FormatException('No video or sound found in the stream');
    }
    await writer.finish(tracks);
  } finally {
    await out.close();
  }
}

// ───────────────────────────── demuxing ─────────────────────────────

const _packet = 188;
const _wrap = 1 << 33; // PTS/DTS are 33-bit counters of a 90 kHz clock
const _clock = 90000;

class _TsDemuxer {
  _TsDemuxer(this.writer, {required this.takeVideo, required this.takeAudio});

  final _Mp4Writer writer;
  final bool takeVideo;
  final bool takeAudio;

  final Set<int> _pmtPids = {};
  final Map<int, _Elementary> _streams = {};
  _Track? video;
  _Track? audio;
  int? _videoPid;
  int? _audioPid;

  Future<void> readFile(String path) async {
    final file = await File(path).open();
    try {
      final head = await file.read(_packet + 1);
      await file.setPosition(0);
      final isTs = head.length > _packet && head[0] == 0x47 && head[_packet] == 0x47;
      if (!isTs) {
        if (head.length >= 3 && (_isId3(head, 0) || (head[0] == 0xff && (head[1] & 0xf6) == 0xf0))) {
          if (takeAudio) {
            await _readPackedAudio(file);
          }
          return;
        }
        throw const FormatException('Not an MPEG-TS stream');
      }
      final buffer = Uint8List(_packet * 4096);
      var carry = 0; // bytes of an unfinished packet at the start of buffer
      while (true) {
        final read = await file.readInto(buffer, carry);
        final end = carry + read;
        if (read == 0) {
          break;
        }
        var i = 0;
        while (i + _packet <= end) {
          if (buffer[i] != 0x47) {
            i = _resync(buffer, i, end);
            continue;
          }
          _onPacket(buffer, i);
          i += _packet;
        }
        carry = end - i;
        buffer.setRange(0, carry, buffer, i);
        await writer.flushIfBig();
      }
      for (final s in _streams.values) {
        await s.flush();
      }
      if (takeAudio && audio == null && _unsupportedAudio) {
        throw const FormatException('AC-3 sound in MPEG-TS is not supported');
      }
    } finally {
      await file.close();
    }
  }

  static bool _isId3(Uint8List b, int i) => b[i] == 0x49 && b[i + 1] == 0x44 && b[i + 2] == 0x33;

  /// "Packed audio" (Apple's HLS sound-only pieces): AAC frames, each piece
  /// starting with an ID3 tag that holds its 90 kHz time stamp.
  Future<void> _readPackedAudio(RandomAccessFile file) async {
    audio = _Track.audio(writer.nextTrackId(), _AudioCodec.aac);
    final stream = _AdtsStream(audio!, writer);
    final carry = BytesBuilder();
    int? pts;
    while (true) {
      final chunk = await file.read(1 << 20);
      final atEnd = chunk.isEmpty;
      carry.add(chunk);
      final b = carry.takeBytes();
      var i = 0;
      while (i + 10 <= b.length) {
        if (_isId3(b, i)) {
          final size = 10 + ((b[i + 6] & 0x7f) << 21 | (b[i + 7] & 0x7f) << 14 | (b[i + 8] & 0x7f) << 7 | (b[i + 9] & 0x7f)) +
              ((b[i + 5] & 0x10) != 0 ? 10 : 0);
          if (i + size > b.length) {
            break;
          }
          pts = _id3Timestamp(b, i, size) ?? pts;
          i += size;
        } else if (b[i] == 0xff && (b[i + 1] & 0xf6) == 0xf0) {
          final length = ((b[i + 3] & 3) << 11) | (b[i + 4] << 3) | (b[i + 5] >> 5);
          if (length < 7) {
            i++;
            continue;
          }
          if (i + length > b.length) {
            break;
          }
          stream.onPayload(Uint8List.sublistView(b, i, i + length), pts, pts);
          pts = null;
          i += length;
        } else {
          i++;
        }
      }
      if (atEnd) {
        break;
      }
      carry.add(Uint8List.sublistView(b, i));
      await writer.flushIfBig();
    }
  }

  /// The time stamp in an ID3 tag's com.apple.streaming.transportStreamTimestamp frame.
  static int? _id3Timestamp(Uint8List b, int start, int size) {
    const owner = 'com.apple.streaming.transportStreamTimestamp';
    var i = start + 10;
    final end = start + size;
    while (i + 10 <= end) {
      final id = String.fromCharCodes(b.sublist(i, i + 4));
      final frameSize = (b[i + 4] << 24) | (b[i + 5] << 16) | (b[i + 6] << 8) | b[i + 7];
      if (frameSize <= 0 || i + 10 + frameSize > end) {
        return null;
      }
      if (id == 'PRIV' && frameSize >= owner.length + 9) {
        final name = String.fromCharCodes(b.sublist(i + 10, i + 10 + owner.length));
        if (name == owner) {
          final at = i + 10 + owner.length + 1;
          var v = 0;
          for (var k = 0; k < 8; k++) {
            v = (v << 8) | b[at + k];
          }
          return v & (_wrap - 1);
        }
      }
      i += 10 + frameSize;
    }
    return null;
  }

  /// The next place where packets line up again after damage.
  static int _resync(Uint8List b, int from, int end) {
    for (var j = from + 1; j + _packet < end; j++) {
      if (b[j] == 0x47 && b[j + _packet] == 0x47) {
        return j;
      }
    }
    return end; // try again with the next read
  }

  void _onPacket(Uint8List p, int at) {
    final start = (p[at + 1] & 0x40) != 0;
    final pid = ((p[at + 1] & 0x1f) << 8) | p[at + 2];
    final control = (p[at + 3] >> 4) & 3;
    var offset = at + 4;
    if ((control & 2) != 0) {
      offset += 1 + p[at + 4];
    }
    if ((control & 1) == 0 || offset >= at + _packet) {
      return; // no payload
    }
    final end = at + _packet;
    if (pid == 0) {
      if (start) {
        _readPat(p, offset + 1 + p[offset], end);
      }
    } else if (_pmtPids.contains(pid)) {
      if (start) {
        _readPmt(p, offset + 1 + p[offset], end);
      }
    } else {
      final stream = _streams[pid];
      if (stream != null) {
        stream.add(p, offset, end, start);
      }
    }
  }

  void _readPat(Uint8List p, int s, int end) {
    if (s + 8 > end || p[s] != 0) {
      return;
    }
    final length = ((p[s + 1] & 0x0f) << 8) | p[s + 2];
    final last = math.min(s + 3 + length - 4, end);
    for (var i = s + 8; i + 4 <= last; i += 4) {
      final program = (p[i] << 8) | p[i + 1];
      if (program != 0) {
        _pmtPids.add(((p[i + 2] & 0x1f) << 8) | p[i + 3]);
      }
    }
  }

  void _readPmt(Uint8List p, int s, int end) {
    if (s + 12 > end || p[s] != 2) {
      return;
    }
    final length = ((p[s + 1] & 0x0f) << 8) | p[s + 2];
    final last = math.min(s + 3 + length - 4, end);
    final infoLength = ((p[s + 10] & 0x0f) << 8) | p[s + 11];
    var i = s + 12 + infoLength;
    while (i + 5 <= last) {
      final type = p[i];
      final pid = ((p[i + 1] & 0x1f) << 8) | p[i + 2];
      final esInfo = ((p[i + 3] & 0x0f) << 8) | p[i + 4];
      final descriptors = p.sublist(i + 5, math.min(i + 5 + esInfo, end));
      _addStream(type, pid, descriptors);
      i += 5 + esInfo;
    }
  }

  void _addStream(int type, int pid, Uint8List descriptors) {
    if (_streams.containsKey(pid)) {
      return;
    }
    switch (type) {
      case 0x1b: // H.264
        if (takeVideo && _videoPid == null) {
          _videoPid = pid;
          video = _Track.video(writer.nextTrackId());
          _streams[pid] = _H264Stream(video!, writer);
        }
      case 0x0f: // AAC in ADTS
        if (takeAudio && _audioPid == null) {
          _audioPid = pid;
          audio = _Track.audio(writer.nextTrackId(), _AudioCodec.aac);
          _streams[pid] = _AdtsStream(audio!, writer);
        }
      case 0x03 || 0x04: // MPEG audio (MP3)
        if (takeAudio && _audioPid == null) {
          _audioPid = pid;
          audio = _Track.audio(writer.nextTrackId(), _AudioCodec.mp3);
          _streams[pid] = _MpegAudioStream(audio!, writer);
        }
      case 0x24: // HEVC
        if (takeVideo && _videoPid == null) {
          throw const FormatException('HEVC video in MPEG-TS is not supported');
        }
      case 0x81 || 0x87: // AC-3, E-AC-3
        _unsupportedAudio = true;
      case 0x06: // private data: AC-3 when its descriptors say so
        for (var i = 0; i + 1 < descriptors.length; i += 2 + descriptors[i + 1]) {
          if (descriptors[i] == 0x6a || descriptors[i] == 0x7a) {
            _unsupportedAudio = true;
          }
        }
    }
  }

  bool _unsupportedAudio = false;
}

/// One elementary stream: collects its PES packets.
abstract class _Elementary {
  _Elementary(this.track, this.writer);

  final _Track track;
  final _Mp4Writer writer;
  final BytesBuilder _pes = BytesBuilder();

  void add(Uint8List p, int from, int end, bool start) {
    if (start && _pes.length > 0) {
      _onPes(_pes.takeBytes());
    }
    if (start || _pes.length > 0) {
      _pes.add(Uint8List.sublistView(p, from, end));
    }
  }

  Future<void> flush() async {
    if (_pes.length > 0) {
      _onPes(_pes.takeBytes());
    }
    await finish();
  }

  void _onPes(Uint8List pes) {
    if (pes.length < 9 || pes[0] != 0 || pes[1] != 0 || pes[2] != 1) {
      return;
    }
    final flags = pes[7] >> 6;
    final headerEnd = 9 + pes[8];
    if (headerEnd > pes.length) {
      return;
    }
    int? pts;
    int? dts;
    if (flags >= 2 && pes.length >= 14) {
      pts = _timestamp(pes, 9);
      dts = flags == 3 && pes.length >= 19 ? _timestamp(pes, 14) : pts;
    }
    onPayload(Uint8List.sublistView(pes, headerEnd), pts, dts);
  }

  static int _timestamp(Uint8List b, int i) =>
      ((b[i] >> 1) & 7) * (1 << 30) + (b[i + 1] << 22) + ((b[i + 2] >> 1) << 15) + (b[i + 3] << 7) + (b[i + 4] >> 1);

  void onPayload(Uint8List data, int? pts, int? dts);

  Future<void> finish() async {}
}

/// Turns 33-bit wrapping timestamps into a steadily rising time line, and
/// closes jumps (stream discontinuities, ad breaks) so playback stays smooth.
class _Timeline {
  int? _lastRaw;
  int _wraps = 0;
  int _shift = 0;
  int? _last;

  /// [expected]: where the next sample should start, to bridge a jump.
  int place(int raw, int? expected) {
    if (_lastRaw != null && raw < _lastRaw! - (_wrap >> 1)) {
      _wraps++;
    } else if (_lastRaw != null && raw > _lastRaw! + (_wrap >> 1)) {
      _wraps--; // a late sample from before the wrap
    }
    _lastRaw = raw;
    var t = raw + _wraps * _wrap + _shift;
    final last = _last;
    if (last != null && expected != null && (t < last - _clock || t > last + 10 * _clock)) {
      _shift += expected - t;
      t = expected;
    }
    _last = t;
    return t;
  }
}

/// H.264 video. Pictures (access units) are found by the H.264 rules, not by
/// transport packets: some streams start a packet with the end of the
/// previous picture. A packet's time stamps belong to the first picture that
/// starts in it.
class _H264Stream extends _Elementary {
  _H264Stream(super.track, super.writer);

  final _Timeline _dtsLine = _Timeline();
  final BytesBuilder _unit = BytesBuilder();
  bool _open = false; // collecting a picture
  bool _hasSlice = false;
  bool _key = false;
  int _dts = 0;
  int _pts = 0;
  int? _nextPts;
  int? _nextDts;

  /// The last NAL unit of the packets so far, from its start code: it may go
  /// on in the next packet (some encoders split NAL units across packets).
  Uint8List _carry = Uint8List(0);

  @override
  void onPayload(Uint8List data, int? pts, int? dts) {
    final old = _carry.length; // bytes that came in earlier packets
    final d = old == 0 ? data : _concat([_carry, data]);
    var start = _nextStart(d, 0);
    var ownTime = false;
    while (start >= 0) {
      final next = _nextStart(d, start + 3);
      if (next < 0) {
        break; // may go on in the next packet
      }
      // This packet's time stamps start with the first NAL that starts in it.
      if (!ownTime && start >= old) {
        _takeTime(pts, dts);
        ownTime = true;
      }
      _addNalAt(d, start + 3, next);
      start = next;
    }
    if (!ownTime) {
      _takeTime(pts, dts);
    }
    _carry = start < 0 ? Uint8List(0) : Uint8List.fromList(Uint8List.sublistView(d, start));
  }

  void _takeTime(int? pts, int? dts) {
    if (pts != null) {
      _nextPts = pts;
      _nextDts = dts;
    }
  }

  void _addNalAt(Uint8List d, int nalStart, int nalEnd) {
    // 00 00 00 01: the zero before belongs to the start code, not the NAL.
    while (nalEnd > nalStart && d[nalEnd - 1] == 0) {
      nalEnd--;
    }
    if (nalEnd > nalStart) {
      _addNal(Uint8List.sublistView(d, nalStart, nalEnd));
    }
  }

  static int _nextStart(Uint8List d, int from) {
    for (var i = from; i + 2 < d.length; i++) {
      if (d[i + 2] > 1) {
        i += 2;
      } else if (d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1) {
        return i;
      }
    }
    return -1;
  }

  void _addNal(Uint8List nal) {
    final type = nal[0] & 0x1f;
    final slice = type == 1 || type == 5;
    // first_mb_in_slice == 0 (its exp-Golomb code is a single 1 bit).
    final firstSlice = slice && nal.length > 1 && (nal[1] & 0x80) != 0;
    final startsPicture = type == 9 ||
        (_hasSlice && (firstSlice || type == 6 || type == 7 || type == 8 || (type >= 14 && type <= 18)));
    if (startsPicture || (!_open && (!slice || firstSlice))) {
      _emit();
      _begin();
    }
    if (!_open) {
      return; // the end of a picture from before the stream starts
    }
    switch (type) {
      case 7: // parameter sets go in the MP4's sample description
        track.addParameterSet(track.sps, nal);
        return;
      case 8:
        track.addParameterSet(track.pps, nal);
        return;
      case 12: // filler
        return;
      case 5:
        _key = true;
    }
    if (slice) {
      _hasSlice = true;
    }
    _unit
      ..addByte(nal.length >> 24)
      ..addByte((nal.length >> 16) & 0xff)
      ..addByte((nal.length >> 8) & 0xff)
      ..addByte(nal.length & 0xff)
      ..add(nal);
  }

  void _begin() {
    _hasSlice = false;
    _key = false;
    final expected = track.samples == 0 ? null : track.lastDts + track.lastDuration;
    final pts = _nextPts;
    final dts = _nextDts;
    if (pts != null && dts != null) {
      var shown = pts - dts;
      if (shown < -(_wrap >> 1)) {
        shown += _wrap;
      } else if (shown > _wrap >> 1) {
        shown -= _wrap;
      }
      _dts = _dtsLine.place(dts, expected);
      _pts = _dts + shown;
      _nextPts = null;
      _nextDts = null;
    } else if (expected != null) {
      _dts = expected; // a picture without its own time: right after the last
      _pts = expected;
    } else {
      _open = false; // no time yet
      return;
    }
    _open = true;
  }

  void _emit() {
    final ready = _open && _hasSlice && track.sps.isNotEmpty && track.pps.isNotEmpty;
    // Start at the first key frame: earlier pictures can't be decoded.
    if (!ready || (track.samples == 0 && !_key)) {
      _unit.clear();
      _open = false;
      return;
    }
    writer.addSample(track, _unit.takeBytes(), dts: _dts, pts: _pts, key: _key);
    _open = false;
  }

  @override
  Future<void> finish() async {
    if (_carry.length > 3) {
      _addNalAt(_carry, 3, _carry.length);
      _carry = Uint8List(0);
    }
    _emit();
  }
}

/// AAC in ADTS frames: each frame becomes one MP4 sample (without its header).
class _AdtsStream extends _Elementary {
  _AdtsStream(super.track, super.writer);

  static const _rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350];

  final BytesBuilder _rest = BytesBuilder();
  final _AudioClock _clockLine = _AudioClock();

  @override
  void onPayload(Uint8List data, int? pts, int? dts) {
    final Uint8List d;
    var firstNew = 0;
    if (_rest.length > 0) {
      firstNew = _rest.length;
      _rest.add(data);
      d = _rest.takeBytes();
    } else {
      d = data;
    }
    var i = 0;
    var ptsUsed = false;
    while (i + 7 <= d.length) {
      if (d[i] != 0xff || (d[i + 1] & 0xf6) != 0xf0) {
        i++;
        continue;
      }
      final protectionAbsent = d[i + 1] & 1;
      final profile = (d[i + 2] >> 6) & 3;
      final rateIndex = (d[i + 2] >> 2) & 0x0f;
      final channels = ((d[i + 2] & 1) << 2) | (d[i + 3] >> 6);
      final length = ((d[i + 3] & 3) << 11) | (d[i + 4] << 3) | (d[i + 5] >> 5);
      final header = protectionAbsent == 1 ? 7 : 9;
      if (rateIndex >= _rates.length || length <= header) {
        i++;
        continue;
      }
      if (i + length > d.length) {
        break; // the rest of this frame comes in the next packet
      }
      if (track.config == null) {
        final objectType = profile + 1;
        track
          ..sampleRate = _rates[rateIndex]
          ..channels = channels == 0 ? 2 : channels
          ..config = Uint8List.fromList([
            (objectType << 3) | (rateIndex >> 1),
            ((rateIndex & 1) << 7) | (channels << 3),
          ]);
      }
      final frames = (d[i + 6] & 3) + 1;
      final starts = pts != null && !ptsUsed && i >= firstNew ? pts : null;
      if (starts != null) {
        ptsUsed = true;
      }
      _clockLine.add(writer, track, d.sublist(i + header, i + length), 1024 * frames, starts);
      i += length;
    }
    if (i < d.length) {
      _rest.add(Uint8List.sublistView(d, i));
    }
  }
}

/// MPEG-1/2 audio (MP3, MP2) frames.
class _MpegAudioStream extends _Elementary {
  _MpegAudioStream(super.track, super.writer);

  static const _rates = [
    [11025, 12000, 8000], // MPEG 2.5
    <int>[],
    [22050, 24000, 16000], // MPEG 2
    [44100, 48000, 32000], // MPEG 1
  ];
  // kbit/s by [MPEG-1?][layer 1,2,3][index]
  static const _v1 = [
    [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
    [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
    [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
  ];
  static const _v2 = [
    [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
    [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
    [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
  ];

  final BytesBuilder _rest = BytesBuilder();
  final _AudioClock _clockLine = _AudioClock();

  @override
  void onPayload(Uint8List data, int? pts, int? dts) {
    final Uint8List d;
    var firstNew = 0;
    if (_rest.length > 0) {
      firstNew = _rest.length;
      _rest.add(data);
      d = _rest.takeBytes();
    } else {
      d = data;
    }
    var i = 0;
    var ptsUsed = false;
    while (i + 4 <= d.length) {
      if (d[i] != 0xff || (d[i + 1] & 0xe0) != 0xe0) {
        i++;
        continue;
      }
      final version = (d[i + 1] >> 3) & 3;
      final layerBits = (d[i + 1] >> 1) & 3; // 3 = layer I, 1 = layer III
      final rateIndex = (d[i + 2] >> 2) & 3;
      final bitrateIndex = d[i + 2] >> 4;
      if (version == 1 || layerBits == 0 || rateIndex == 3 || bitrateIndex == 0 || bitrateIndex == 15) {
        i++;
        continue;
      }
      final layer = 4 - layerBits; // 1, 2, 3
      final rate = _rates[version][rateIndex];
      final kbps = (version == 3 ? _v1 : _v2)[layer - 1][bitrateIndex];
      final padding = (d[i + 2] >> 1) & 1;
      final int length;
      final int samples;
      if (layer == 1) {
        length = (12 * kbps * 1000 ~/ rate + padding) * 4;
        samples = 384;
      } else if (layer == 3 && version != 3) {
        length = 72 * kbps * 1000 ~/ rate + padding;
        samples = 576;
      } else {
        length = 144 * kbps * 1000 ~/ rate + padding;
        samples = 1152;
      }
      if (length < 4) {
        i++;
        continue;
      }
      if (i + length > d.length) {
        break;
      }
      if (track.sampleRate == 0) {
        track
          ..sampleRate = rate
          ..channels = (d[i + 3] >> 6) == 3 ? 1 : 2
          ..mpegVersion = version;
      }
      final starts = pts != null && !ptsUsed && i >= firstNew ? pts : null;
      if (starts != null) {
        ptsUsed = true;
      }
      _clockLine.add(writer, track, d.sublist(i, i + length), samples, starts);
      i += length;
    }
    if (i < d.length) {
      _rest.add(Uint8List.sublistView(d, i));
    }
  }
}

/// Times sound frames: frames follow each other back to back, counted in the
/// sound's own clock. A packet's time stamp only matters for where the sound
/// starts and for real gaps (missing sound), which are kept as silence.
class _AudioClock {
  final _Timeline _line = _Timeline();
  int? _origin; // 90 kHz time of the first frame
  int _done = 0; // samples so far

  void add(_Mp4Writer writer, _Track track, Uint8List frame, int samples, int? pts) {
    final rate = track.sampleRate;
    int? next = _origin == null ? null : _origin! + (_done * _clock / rate).round();
    if (pts != null) {
      final placed = _line.place(pts, next);
      if (next == null) {
        _origin = placed;
        next = placed;
      } else if (placed > next + 2 * samples * _clock ~/ rate) {
        final gap = ((placed - next) * rate / _clock).round();
        track.extendLast(gap);
        _done += gap;
        next = placed;
      }
    }
    if (next == null) {
      return; // sound before the first time stamp is dropped
    }
    writer.addSample(track, frame, dts: next, pts: next, key: true, duration: samples);
    _done += samples;
  }
}

// ───────────────────────────── tracks ─────────────────────────────

enum _AudioCodec { aac, mp3 }

class _Track {
  _Track.video(this.id)
      : isVideo = true,
        codec = null,
        timescale = _clock;
  _Track.audio(this.id, this.codec)
      : isVideo = false,
        timescale = 0;

  final int id;
  final bool isVideo;
  final _AudioCodec? codec;
  int timescale;

  // Video
  final List<Uint8List> sps = [];
  final List<Uint8List> pps = [];

  // Sound
  int sampleRate = 0;
  int channels = 2;
  int mpegVersion = 3;
  Uint8List? config; // AAC AudioSpecificConfig

  // Sample tables
  final List<int> sizes = [];
  final List<int> dts = []; // 90 kHz (video) or the sound's rate
  final List<int> offsets = []; // presentation minus decoding time (video)
  final List<int> durations = [];
  final List<int> keys = []; // 1-based sample numbers of key frames
  final List<int> chunkOffsets = [];
  final List<int> chunkSamples = [];
  int? firstPts; // 90 kHz

  int get samples => sizes.length;
  int get lastDts => dts.isEmpty ? 0 : dts.last;
  int get lastDuration => durations.isEmpty ? 3000 : durations.last;

  void addParameterSet(List<Uint8List> list, Uint8List nal) {
    for (final known in list) {
      if (_same(known, nal)) {
        return;
      }
    }
    if (list.length < 31) {
      list.add(Uint8List.fromList(nal));
    }
  }

  void extendLast(int extra) {
    if (durations.isNotEmpty) {
      durations[durations.length - 1] += extra;
    }
  }

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }
}

// ───────────────────────────── MP4 writing ─────────────────────────────

class _Mp4Writer {
  _Mp4Writer(this._out);

  final RandomAccessFile _out;
  final BytesBuilder _pending = BytesBuilder(copy: false);
  int _position = 0; // file position where _pending begins
  int _mdatStart = 0;
  int _tracks = 0;
  _Track? _lastTrack;

  int nextTrackId() => ++_tracks;

  Future<void> start() async {
    final ftyp = _box('ftyp', [
      _ascii('isom'),
      _u32(0x200),
      _ascii('isom'),
      _ascii('iso2'),
      _ascii('avc1'),
      _ascii('mp41'),
    ]);
    _pending.add(ftyp);
    _mdatStart = ftyp.length;
    // mdat with a 64-bit size, filled in at the end.
    _pending
      ..add(_u32(1))
      ..add(_ascii('mdat'))
      ..add(_u64(0));
  }

  int get _cursor => _position + _pending.length;

  void addSample(_Track t, Uint8List data, {required int dts, required int pts, required bool key, int? duration}) {
    if (t.isVideo) {
      if (t.samples > 0) {
        var delta = dts - t.dts.last;
        if (delta <= 0) {
          // Same or backwards decoding time: keep the order, one tick later.
          delta = 1;
          dts = t.dts.last + 1;
        }
        t.durations[t.samples - 1] = delta;
      }
      t
        ..dts.add(dts)
        ..offsets.add(pts - dts)
        ..durations.add(t.lastDuration);
      if (key) {
        t.keys.add(t.samples + 1);
      }
      t.firstPts ??= pts;
    } else {
      if (t.timescale == 0) {
        t.timescale = t.sampleRate;
        t.firstPts = pts;
      }
      t.durations.add(duration!);
    }
    if (!identical(_lastTrack, t) || t.chunkSamples.last >= 512) {
      t.chunkOffsets.add(_cursor);
      t.chunkSamples.add(0);
      _lastTrack = t;
    }
    t.chunkSamples[t.chunkSamples.length - 1]++;
    t.sizes.add(data.length);
    _pending.add(data);
  }

  Future<void> flushIfBig() async {
    if (_pending.length >= 1 << 20) {
      await _flush();
    }
  }

  Future<void> _flush() async {
    if (_pending.length == 0) {
      return;
    }
    final bytes = _pending.takeBytes();
    await _out.setPosition(_position);
    await _out.writeFrom(bytes);
    _position += bytes.length;
  }

  Future<void> finish(List<_Track> tracks) async {
    await _flush();
    final mdatSize = _position - _mdatStart;
    await _out.setPosition(_mdatStart + 8);
    await _out.writeFrom(_u64(mdatSize));
    await _out.setPosition(_position);
    await _out.writeFrom(_moov(tracks));
  }

  // ── moov ──

  static const _movieScale = 1000;

  Uint8List _moov(List<_Track> tracks) {
    // Where each track starts, so picture and sound stay in sync.
    final starts = [for (final t in tracks) t.firstPts ?? 0];
    var origin = starts.reduce(math.min);
    if (starts.reduce(math.max) - origin > 10 * _clock) {
      origin = starts.reduce(math.max); // unrelated clocks: start both at once
    }
    final traks = <Uint8List>[];
    var movieDuration = 0;
    for (var i = 0; i < tracks.length; i++) {
      final t = tracks[i];
      final mediaDuration = t.durations.fold<int>(0, (a, b) => a + b);
      final delay = math.max(0, starts[i] - origin) * _movieScale ~/ _clock;
      final shown = mediaDuration * _movieScale ~/ t.timescale;
      movieDuration = math.max(movieDuration, delay + shown);
      traks.add(_trak(t, mediaDuration, delay, shown));
    }
    return _box('moov', [
      _mvhd(movieDuration, tracks.map((t) => t.id).reduce(math.max) + 1),
      ...traks,
    ]);
  }

  Uint8List _mvhd(int duration, int nextTrack) => _fullBox('mvhd', 1, 0, [
        _u64(0), // created
        _u64(0), // modified
        _u32(_movieScale),
        _u64(duration),
        _u32(0x00010000), // rate 1.0
        _u16(0x0100), // volume 1.0
        Uint8List(10),
        _matrix,
        Uint8List(24),
        _u32(nextTrack),
      ]);

  static final Uint8List _matrix = _concat([
    _u32(0x00010000), _u32(0), _u32(0), //
    _u32(0), _u32(0x00010000), _u32(0),
    _u32(0), _u32(0), _u32(0x40000000),
  ]);

  Uint8List _trak(_Track t, int mediaDuration, int delay, int shown) {
    final size = t.isVideo ? _SpsInfo.read(t.sps.first) : null;
    // Presentation before decoding (badly stamped streams): shift so every
    // offset is zero or more, as MP4 wants.
    final shift = t.isVideo && t.offsets.isNotEmpty ? math.min(0, t.offsets.reduce(math.min)) : 0;
    final mediaStart = t.isVideo && t.offsets.isNotEmpty ? t.offsets.first - shift : 0;
    final edits = <Uint8List>[
      if (delay > 0) ...[_u64(delay), Uint8List(8)..fillRange(0, 8, 0xff), _u32(0x00010000)],
      _u64(shown), _u64(mediaStart), _u32(0x00010000),
    ];
    return _box('trak', [
      _fullBox('tkhd', 1, 3, [
        _u64(0),
        _u64(0),
        _u32(t.id),
        _u32(0),
        _u64(delay + shown),
        Uint8List(8),
        _u16(0), // layer
        _u16(t.isVideo ? 0 : 1), // alternate group
        _u16(t.isVideo ? 0 : 0x0100), // volume
        _u16(0),
        _matrix,
        _u32((size?.width ?? 0) << 16),
        _u32((size?.height ?? 0) << 16),
      ]),
      _box('edts', [
        _fullBox('elst', 1, 0, [_u32(delay > 0 ? 2 : 1), ...edits]),
      ]),
      _box('mdia', [
        _fullBox('mdhd', 1, 0, [
          _u64(0),
          _u64(0),
          _u32(t.timescale),
          _u64(mediaDuration),
          _u16(0x55c4), // "und"
          _u16(0),
        ]),
        _fullBox('hdlr', 0, 0, [
          _u32(0),
          _ascii(t.isVideo ? 'vide' : 'soun'),
          Uint8List(12),
          _ascii(t.isVideo ? 'VideoHandler\u0000' : 'SoundHandler\u0000'),
        ]),
        _box('minf', [
          if (t.isVideo) _fullBox('vmhd', 0, 1, [Uint8List(8)]) else _fullBox('smhd', 0, 0, [Uint8List(4)]),
          _box('dinf', [
            _fullBox('dref', 0, 0, [_u32(1), _fullBox('url ', 0, 1, [])]),
          ]),
          _stbl(t, size, shift),
        ]),
      ]),
    ]);
  }

  Uint8List _stbl(_Track t, _SpsInfo? size, int shift) {
    final wide = t.chunkOffsets.isNotEmpty && t.chunkOffsets.last > 0xffffffff;
    return _box('stbl', [
      _fullBox('stsd', 0, 0, [_u32(1), t.isVideo ? _avc1(t, size!) : _mp4a(t)]),
      _fullBox('stts', 0, 0, _runs(t.durations, (count, value) => [_u32(count), _u32(value)])),
      if (t.isVideo && t.offsets.any((o) => o != shift))
        _fullBox('ctts', 0, 0, _runs([for (final o in t.offsets) o - shift], (count, value) => [_u32(count), _u32(value)])),
      if (t.isVideo && t.keys.length < t.samples)
        _fullBox('stss', 0, 0, [_u32(t.keys.length), for (final k in t.keys) _u32(k)]),
      _fullBox('stsc', 0, 0, _stscEntries(t)),
      _fullBox('stsz', 0, 0, [_u32(0), _u32(t.samples), _u32List(t.sizes)]),
      if (wide)
        _fullBox('co64', 0, 0, [_u32(t.chunkOffsets.length), for (final o in t.chunkOffsets) _u64(o)])
      else
        _fullBox('stco', 0, 0, [_u32(t.chunkOffsets.length), _u32List(t.chunkOffsets)]),
    ]);
  }

  /// Run-length table: an entry count, then one entry per run of equal values.
  static List<Uint8List> _runs(List<int> values, List<Uint8List> Function(int count, int value) entry) {
    final parts = <Uint8List>[];
    var i = 0;
    var runs = 0;
    while (i < values.length) {
      var j = i + 1;
      while (j < values.length && values[j] == values[i]) {
        j++;
      }
      parts.addAll(entry(j - i, values[i]));
      runs++;
      i = j;
    }
    return [_u32(runs), ...parts];
  }

  static List<Uint8List> _stscEntries(_Track t) {
    final parts = <Uint8List>[];
    var entries = 0;
    int? previous;
    for (var c = 0; c < t.chunkSamples.length; c++) {
      if (t.chunkSamples[c] != previous) {
        parts.addAll([_u32(c + 1), _u32(t.chunkSamples[c]), _u32(1)]);
        entries++;
        previous = t.chunkSamples[c];
      }
    }
    return [_u32(entries), ...parts];
  }

  Uint8List _avc1(_Track t, _SpsInfo size) {
    final sps = t.sps.first;
    final avcC = _box('avcC', [
      Uint8List.fromList([1, sps[1], sps[2], sps[3], 0xff, 0xe0 | t.sps.length]),
      for (final s in t.sps) ...[_u16(s.length), s],
      Uint8List.fromList([t.pps.length]),
      for (final p in t.pps) ...[_u16(p.length), p],
      // High profiles carry the picture format too (Apple's decoder wants it).
      if (const [100, 110, 122, 144].contains(sps[1]))
        Uint8List.fromList([0xfc | size.chroma, 0xf8 | size.lumaBits, 0xf8 | size.chromaBits, 0]),
    ]);
    return _box('avc1', [
      Uint8List(6),
      _u16(1), // data reference
      Uint8List(16),
      _u16(size.width),
      _u16(size.height),
      _u32(0x00480000), // 72 dpi
      _u32(0x00480000),
      _u32(0),
      _u16(1), // one frame per sample
      Uint8List(32), // compressor name
      _u16(0x0018),
      _u16(0xffff),
      avcC,
    ]);
  }

  Uint8List _mp4a(_Track t) {
    final aac = t.codec == _AudioCodec.aac;
    final specific = aac ? _descriptor(5, t.config!) : Uint8List(0);
    final decoderConfig = _descriptor(4, _concat([
      Uint8List.fromList([
        aac ? 0x40 : (t.mpegVersion == 3 ? 0x6b : 0x69),
        0x15, // audio stream
        0, 0, 0, // buffer size
      ]),
      _u32(0), // max bit rate
      _u32(0), // average bit rate
      specific,
    ]));
    final es = _descriptor(3, _concat([
      _u16(t.id),
      Uint8List.fromList([0]),
      decoderConfig,
      _descriptor(6, Uint8List.fromList([2])),
    ]));
    return _box('mp4a', [
      Uint8List(6),
      _u16(1),
      Uint8List(8),
      _u16(t.channels),
      _u16(16),
      _u32(0),
      _u32(t.sampleRate << 16),
      _fullBox('esds', 0, 0, [es]),
    ]);
  }

  static Uint8List _descriptor(int tag, Uint8List body) => _concat([
        Uint8List.fromList([tag, 0x80, 0x80, 0x80, body.length & 0x7f]),
        body,
      ]);
}

/// Picture size from an H.264 sequence parameter set.
class _SpsInfo {
  const _SpsInfo(this.width, this.height, {this.chroma = 1, this.lumaBits = 0, this.chromaBits = 0});

  final int width;
  final int height;

  /// chroma_format_idc, and bit depths minus 8.
  final int chroma;
  final int lumaBits;
  final int chromaBits;

  static _SpsInfo read(Uint8List nal) {
    try {
      final r = _Bits(_unescape(nal), 8); // skip the NAL header
      final profile = r.bits(8);
      r.bits(16); // constraints, level
      r.ue(); // sps id
      var chroma = 1;
      var lumaBits = 0;
      var chromaBits = 0;
      if (const [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile)) {
        chroma = r.ue();
        if (chroma == 3) {
          r.bits(1);
        }
        lumaBits = r.ue();
        chromaBits = r.ue();
        r.bits(1);
        if (r.bits(1) == 1) {
          for (var i = 0; i < (chroma != 3 ? 8 : 12); i++) {
            if (r.bits(1) == 1) {
              _skipScalingList(r, i < 6 ? 16 : 64);
            }
          }
        }
      }
      r.ue(); // log2 max frame num
      final pocType = r.ue();
      if (pocType == 0) {
        r.ue();
      } else if (pocType == 1) {
        r.bits(1);
        r.se();
        r.se();
        final cycle = r.ue();
        for (var i = 0; i < cycle; i++) {
          r.se();
        }
      }
      r.ue(); // reference frames
      r.bits(1);
      final widthMbs = r.ue() + 1;
      final heightUnits = r.ue() + 1;
      final frameMbsOnly = r.bits(1);
      if (frameMbsOnly == 0) {
        r.bits(1);
      }
      r.bits(1);
      var cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0;
      if (r.bits(1) == 1) {
        cropLeft = r.ue();
        cropRight = r.ue();
        cropTop = r.ue();
        cropBottom = r.ue();
      }
      final cropX = chroma == 1 || chroma == 2 ? 2 : 1;
      final cropY = (chroma == 1 ? 2 : 1) * (2 - frameMbsOnly);
      final width = widthMbs * 16 - (cropLeft + cropRight) * cropX;
      final height = (2 - frameMbsOnly) * heightUnits * 16 - (cropTop + cropBottom) * cropY;
      if (width <= 0 || height <= 0 || width > 16384 || height > 16384) {
        return const _SpsInfo(0, 0);
      }
      return _SpsInfo(width, height, chroma: chroma & 3, lumaBits: lumaBits & 7, chromaBits: chromaBits & 7);
    } on RangeError {
      return const _SpsInfo(0, 0);
    }
  }

  static void _skipScalingList(_Bits r, int size) {
    var last = 8, next = 8;
    for (var j = 0; j < size; j++) {
      if (next != 0) {
        next = (last + r.se() + 256) % 256;
      }
      last = next == 0 ? last : next;
    }
  }

  /// Removes emulation-prevention bytes (00 00 03 → 00 00).
  static Uint8List _unescape(Uint8List d) {
    final out = BytesBuilder();
    var zeros = 0;
    for (final b in d) {
      if (zeros >= 2 && b == 3) {
        zeros = 0;
        continue;
      }
      out.addByte(b);
      zeros = b == 0 ? zeros + 1 : 0;
    }
    return out.takeBytes();
  }
}

class _Bits {
  _Bits(this._d, this._pos);

  final Uint8List _d;
  int _pos;

  int bits(int n) {
    var v = 0;
    for (var i = 0; i < n; i++) {
      final byte = _d[_pos >> 3];
      v = (v << 1) | ((byte >> (7 - (_pos & 7))) & 1);
      _pos++;
    }
    return v;
  }

  int ue() {
    var zeros = 0;
    while (bits(1) == 0) {
      zeros++;
      if (zeros > 31) {
        throw RangeError('bad exp-Golomb code');
      }
    }
    return (1 << zeros) - 1 + (zeros == 0 ? 0 : bits(zeros));
  }

  int se() {
    final v = ue();
    return v.isOdd ? (v + 1) >> 1 : -(v >> 1);
  }
}

// ───────────────────────────── byte helpers ─────────────────────────────

Uint8List _box(String type, List<Uint8List> parts) {
  final body = _concat(parts);
  return _concat([_u32(body.length + 8), _ascii(type), body]);
}

Uint8List _fullBox(String type, int version, int flags, List<Uint8List> parts) =>
    _box(type, [Uint8List.fromList([version, (flags >> 16) & 0xff, (flags >> 8) & 0xff, flags & 0xff]), ...parts]);

Uint8List _concat(List<Uint8List> parts) {
  final b = BytesBuilder(copy: false);
  for (final p in parts) {
    b.add(p);
  }
  return b.takeBytes();
}

Uint8List _ascii(String s) => Uint8List.fromList(s.codeUnits);

Uint8List _u16(int v) => Uint8List(2)..buffer.asByteData().setUint16(0, v);

Uint8List _u32(int v) => Uint8List(4)..buffer.asByteData().setUint32(0, v & 0xffffffff);

Uint8List _u64(int v) => Uint8List(8)..buffer.asByteData().setUint64(0, v);

Uint8List _u32List(List<int> values) {
  final out = Uint8List(values.length * 4);
  final view = out.buffer.asByteData();
  for (var i = 0; i < values.length; i++) {
    view.setUint32(i * 4, values[i] & 0xffffffff);
  }
  return out;
}
