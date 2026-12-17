import 'dart:convert';
import 'dart:io';

/// Extension of a file that is still downloading.
const String partExtension = 'mdmpart';

/// The file name in a `Content-Disposition` header. Prefers RFC 5987 `filename*`.
String? fileNameFromContentDisposition(String value) {
  String? plain;
  String? extended;
  for (final part in _splitParams(value)) {
    final eq = part.indexOf('=');
    if (eq < 0) {
      continue;
    }
    final key = part.substring(0, eq).trim().toLowerCase();
    final v = part.substring(eq + 1).trim();
    if (key == 'filename*') {
      // charset'language'percent-encoded
      final pieces = _stripQuotes(v).split("'");
      if (pieces.length >= 3) {
        final charset = pieces[0].toLowerCase();
        final bytes = _percentDecodeBytes(pieces.sublist(2).join("'"));
        extended = (charset == 'iso-8859-1' || charset == 'latin1')
            ? latin1.decode(bytes)
            : utf8.decode(bytes, allowMalformed: true);
      }
    } else if (key == 'filename') {
      plain = v.startsWith('"') ? _unquote(v.substring(1)) : _percentDecode(v);
    }
  }
  final name = extended ?? plain;
  return (name == null || name.trim().isEmpty) ? null : name;
}

/// Splits `a; b="x;y"; c` on semicolons outside quotes.
List<String> _splitParams(String s) {
  final out = <String>[];
  final cur = StringBuffer();
  var inQuotes = false;
  var escaped = false;
  for (final c in s.split('')) {
    if (escaped) {
      cur.write(c);
      escaped = false;
    } else if (c == r'\' && inQuotes) {
      cur.write(c);
      escaped = true;
    } else if (c == '"') {
      inQuotes = !inQuotes;
      cur.write(c);
    } else if (c == ';' && !inQuotes) {
      out.add(cur.toString());
      cur.clear();
    } else {
      cur.write(c);
    }
  }
  out.add(cur.toString());
  return out;
}

String _stripQuotes(String s) => s.length >= 2 && s.startsWith('"') && s.endsWith('"') ? s.substring(1, s.length - 1) : s;

/// Text after an opening quote, up to the closing quote, with `\x` escapes removed.
String _unquote(String s) {
  final out = StringBuffer();
  var escaped = false;
  for (final c in s.split('')) {
    if (escaped) {
      out.write(c);
      escaped = false;
    } else if (c == r'\') {
      escaped = true;
    } else if (c == '"') {
      break;
    } else {
      out.write(c);
    }
  }
  return out.toString();
}

List<int> _percentDecodeBytes(String s) {
  final out = <int>[];
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c == 0x25 && i + 2 < s.length) {
      final hex = int.tryParse(s.substring(i + 1, i + 3), radix: 16);
      if (hex != null) {
        out.add(hex);
        i += 2;
        continue;
      }
    }
    out.addAll(utf8.encode(String.fromCharCode(c)));
  }
  return out;
}

String _percentDecode(String s) => utf8.decode(_percentDecodeBytes(s), allowMalformed: true);

/// Last non-empty path segment of a URL, percent-decoded.
String? fileNameFromUrl(Uri url) {
  final segments = url.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) {
    return null;
  }
  final name = segments.last;
  return name.trim().isEmpty ? null : name;
}

/// A file extension for a MIME type, ignoring generic binary types.
String? extensionForMime(String mime) {
  final essence = mime.split(';').first.trim().toLowerCase();
  return const {
    'video/mp4': 'mp4',
    'video/webm': 'webm',
    'video/x-matroska': 'mkv',
    'video/quicktime': 'mov',
    'video/3gpp': '3gp',
    'video/mp2t': 'ts',
    'video/x-flv': 'flv',
    'audio/mpeg': 'mp3',
    'audio/mp4': 'm4a',
    'audio/aac': 'aac',
    'audio/ogg': 'ogg',
    'audio/opus': 'opus',
    'audio/wav': 'wav',
    'audio/flac': 'flac',
    'image/jpeg': 'jpg',
    'image/png': 'png',
    'image/gif': 'gif',
    'image/webp': 'webp',
    'text/plain': 'txt',
    'text/html': 'html',
    'application/json': 'json',
    'application/zip': 'zip',
    'application/pdf': 'pdf',
    'application/vnd.android.package-archive': 'apk',
    'application/vnd.apple.mpegurl': 'm3u8',
    'application/x-mpegurl': 'm3u8',
    'application/dash+xml': 'mpd',
  }[essence];
}

/// A name that is safe on Android and iOS file systems, and not too long.
String sanitizeFileName(String name) {
  var s = name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_').trim();
  s = s.replaceAll(RegExp(r'[. ]+$'), '');
  if (s.isEmpty || s == '.' || s == '..') {
    s = 'download';
  }
  const max = 180; // leave room for " (2)" and ".mdmpart"
  if (s.length > max) {
    final (stem, ext) = splitExtension(s);
    final extLength = ext == null ? 0 : ext.length + 1;
    final keep = stem.substring(0, (max - extLength).clamp(1, stem.length));
    s = ext == null ? keep : '$keep.$ext';
  }
  return s;
}

/// `name.ext` → (`name`, `ext`). Dot files have no extension.
(String, String?) splitExtension(String name) {
  final i = name.lastIndexOf('.');
  if (i > 0 && i < name.length - 1) {
    return (name.substring(0, i), name.substring(i + 1));
  }
  return (name, null);
}

/// The best file name from what the server told us.
String resolveFileName({
  String? contentDisposition,
  required Uri finalUrl,
  required Uri originalUrl,
  String? contentType,
}) {
  var raw = (contentDisposition == null ? null : fileNameFromContentDisposition(contentDisposition)) ??
      fileNameFromUrl(finalUrl) ??
      fileNameFromUrl(originalUrl) ??
      'download';
  // Content-Disposition may carry a path; keep only the last part.
  raw = raw.split(RegExp(r'[/\\]')).last;
  var name = sanitizeFileName(raw);
  if (splitExtension(name).$2 == null && contentType != null) {
    final ext = extensionForMime(contentType);
    if (ext != null) {
      name = '$name.$ext';
    }
  }
  return name;
}

/// Path of the in-progress file for [name] in [dir].
String partPath(String dir, String name) => '$dir${Platform.pathSeparator}$name.$partExtension';

/// [name], or `name (2).ext`, `name (3).ext`…: the first one not taken by a
/// finished or in-progress file in [dir].
String uniqueFileName(String dir, String name) {
  bool taken(String n) =>
      File('$dir${Platform.pathSeparator}$n').existsSync() || File(partPath(dir, n)).existsSync();
  if (!taken(name)) {
    return name;
  }
  final (stem, ext) = splitExtension(name);
  for (var i = 2; i < 10000; i++) {
    final candidate = ext == null ? '$stem ($i)' : '$stem ($i).$ext';
    if (!taken(candidate)) {
      return candidate;
    }
  }
  return name;
}
