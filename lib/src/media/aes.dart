import 'dart:typed_data';

/// AES-128-CBC decryption for HLS pieces, written for speed: lookup tables
/// over whole 32-bit words read straight from memory (the classic "T-table"
/// form, in little-endian order like every phone). Streams are often fully
/// encrypted, so this work grows with every byte downloaded; a general crypto
/// library in Dart managed only a few MB/s.
class Aes128Cbc {
  Aes128Cbc(Uint8List key) : _dk = _decryptionKeys(key);

  /// Round keys in decryption order (11 rounds × 4 words), little-endian.
  final Uint32List _dk;

  /// Decrypts [data] (a multiple of 16 bytes) with [iv]; no padding is removed.
  Uint8List decrypt(Uint8List data, Uint8List iv) {
    if (data.length % 16 != 0 || iv.length != 16) {
      throw ArgumentError('AES-CBC works on 16-byte blocks');
    }
    if (Endian.host != Endian.little) {
      throw UnsupportedError('Big-endian processors are not supported');
    }
    // Word access needs 4-byte alignment.
    final input = data.offsetInBytes % 4 == 0 ? data : Uint8List.fromList(data);
    final c = input.buffer.asUint32List(input.offsetInBytes, input.length >> 2);
    final out = Uint8List(data.length);
    final p = out.buffer.asUint32List();
    final ivWords = Uint8List.fromList(iv).buffer.asUint32List();
    final dk = _dk;
    final t = _t;
    final td0 = t.td0, td1 = t.td1, td2 = t.td2, td3 = t.td3, si = t.si;
    final k40 = dk[40], k41 = dk[41], k42 = dk[42], k43 = dk[43];
    var p0 = ivWords[0], p1 = ivWords[1], p2 = ivWords[2], p3 = ivWords[3];
    for (var i = 0; i < c.length; i += 4) {
      final c0 = c[i], c1 = c[i + 1], c2 = c[i + 2], c3 = c[i + 3];
      var s0 = c0 ^ dk[0], s1 = c1 ^ dk[1], s2 = c2 ^ dk[2], s3 = c3 ^ dk[3];
      for (var k = 4; k < 40; k += 4) {
        final t0 = td0[s0 & 255] ^ td1[(s3 >> 8) & 255] ^ td2[(s2 >> 16) & 255] ^ td3[s1 >> 24] ^ dk[k];
        final t1 = td0[s1 & 255] ^ td1[(s0 >> 8) & 255] ^ td2[(s3 >> 16) & 255] ^ td3[s2 >> 24] ^ dk[k + 1];
        final t2 = td0[s2 & 255] ^ td1[(s1 >> 8) & 255] ^ td2[(s0 >> 16) & 255] ^ td3[s3 >> 24] ^ dk[k + 2];
        final t3 = td0[s3 & 255] ^ td1[(s2 >> 8) & 255] ^ td2[(s1 >> 16) & 255] ^ td3[s0 >> 24] ^ dk[k + 3];
        s0 = t0;
        s1 = t1;
        s2 = t2;
        s3 = t3;
      }
      p[i] = (si[s0 & 255] | (si[(s3 >> 8) & 255] << 8) | (si[(s2 >> 16) & 255] << 16) | (si[s1 >> 24] << 24)) ^ k40 ^ p0;
      p[i + 1] = (si[s1 & 255] | (si[(s0 >> 8) & 255] << 8) | (si[(s3 >> 16) & 255] << 16) | (si[s2 >> 24] << 24)) ^ k41 ^ p1;
      p[i + 2] = (si[s2 & 255] | (si[(s1 >> 8) & 255] << 8) | (si[(s0 >> 16) & 255] << 16) | (si[s3 >> 24] << 24)) ^ k42 ^ p2;
      p[i + 3] = (si[s3 & 255] | (si[(s2 >> 8) & 255] << 8) | (si[(s1 >> 16) & 255] << 16) | (si[s0 >> 24] << 24)) ^ k43 ^ p3;
      p0 = c0;
      p1 = c1;
      p2 = c2;
      p3 = c3;
    }
    return out;
  }

  static Uint32List _decryptionKeys(Uint8List key) {
    if (key.length != 16) {
      throw ArgumentError('AES-128 needs a 16-byte key');
    }
    final s = _t.s;
    // The key schedule, in the standard big-endian word order.
    final w = Uint32List(44);
    for (var i = 0; i < 4; i++) {
      w[i] = (key[i * 4] << 24) | (key[i * 4 + 1] << 16) | (key[i * 4 + 2] << 8) | key[i * 4 + 3];
    }
    var rcon = 1;
    for (var i = 4; i < 44; i++) {
      var t = w[i - 1];
      if (i % 4 == 0) {
        // RotWord, SubWord, round constant.
        t = (s[(t >> 16) & 255] << 24) | (s[(t >> 8) & 255] << 16) | (s[t & 255] << 8) | s[t >> 24];
        t ^= rcon << 24;
        rcon = _xtime(rcon);
      }
      w[i] = w[i - 4] ^ t;
    }
    // Rounds in reverse; the middle ones get InvMixColumns (the equivalent
    // inverse cipher), then every word is turned little-endian.
    final dk = Uint32List(44);
    for (var r = 0; r <= 10; r++) {
      for (var j = 0; j < 4; j++) {
        var x = w[(10 - r) * 4 + j];
        if (r > 0 && r < 10) {
          // Td tables are little-endian: index by bytes, then swap back.
          x = _swap(_t.td0[s[x >> 24]] ^ _t.td1[s[(x >> 16) & 255]] ^ _t.td2[s[(x >> 8) & 255]] ^ _t.td3[s[x & 255]]);
        }
        dk[r * 4 + j] = _swap(x);
      }
    }
    return dk;
  }

  static int _swap(int x) => ((x & 0xff) << 24) | ((x & 0xff00) << 8) | ((x >> 8) & 0xff00) | (x >> 24);

  static int _xtime(int x) => ((x << 1) ^ ((x & 0x80) != 0 ? 0x1b : 0)) & 0xff;

  static final _Tables _t = _Tables();
}

/// The S-box, its inverse and the decryption tables (little-endian), computed
/// once from the field arithmetic rather than typed in.
class _Tables {
  _Tables() {
    // Multiplicative inverses in GF(2^8) via powers of the generator 3.
    final exp = List<int>.filled(256, 0), log = List<int>.filled(256, 0);
    var x = 1;
    for (var i = 0; i < 255; i++) {
      exp[i] = x;
      log[x] = i;
      x ^= Aes128Cbc._xtime(x);
    }
    for (var a = 0; a < 256; a++) {
      final inv = a == 0 ? 0 : exp[(255 - log[a]) % 255];
      var b = inv;
      var r = inv;
      for (var k = 0; k < 4; k++) {
        b = ((b << 1) | (b >> 7)) & 0xff;
        r ^= b;
      }
      r ^= 0x63;
      s[a] = r;
      si[r] = a;
    }
    int mul(int a, int b) => (a == 0 || b == 0) ? 0 : exp[(log[a] + log[b]) % 255];
    for (var a = 0; a < 256; a++) {
      final v = si[a];
      // Bytes in memory order: 0e·v, 09·v, 0d·v, 0b·v; each next table rotates by one byte.
      final w = mul(v, 0x0e) | (mul(v, 0x09) << 8) | (mul(v, 0x0d) << 16) | (mul(v, 0x0b) << 24);
      td0[a] = w;
      td1[a] = ((w << 8) & 0xffffffff) | (w >> 24);
      td2[a] = ((w << 16) & 0xffffffff) | (w >> 16);
      td3[a] = ((w << 24) & 0xffffffff) | (w >> 8);
    }
  }

  final Uint8List s = Uint8List(256);
  final Uint8List si = Uint8List(256);
  final Uint32List td0 = Uint32List(256);
  final Uint32List td1 = Uint32List(256);
  final Uint32List td2 = Uint32List(256);
  final Uint32List td3 = Uint32List(256);
}
