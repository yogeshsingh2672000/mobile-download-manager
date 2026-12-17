import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'errors.dart';

/// A response together with the address it finally came from (after redirects).
class HttpResult {
  HttpResult(this.response, this.finalUrl);

  final HttpClientResponse response;
  final Uri finalUrl;

  int get status => response.statusCode;
}

/// Everything needed to (re)request one download's address.
class HttpSession {
  HttpSession({
    required this.client,
    required this.url,
    required this.userAgent,
    required this.readTimeout,
    this.maxRequest,
    Map<String, String> headers = const {},
    String? referrer,
    String? cookies,
  }) : finalUrl = url {
    extraHeaders.addAll(headers);
    if (referrer != null && referrer.isNotEmpty) {
      extraHeaders[HttpHeaders.refererHeader] = referrer;
    }
    if (cookies != null && cookies.isNotEmpty) {
      extraHeaders[HttpHeaders.cookieHeader] = cookies;
    }
    // user:pass@host in the address becomes Basic credentials.
    if (url.userInfo.isNotEmpty) {
      _basic = 'Basic ${base64.encode(utf8.encode(Uri.decodeComponent(url.userInfo)))}';
    }
  }

  /// Parses and checks [address]; throws [EngineError] when it can't be downloaded.
  static Uri parseUrl(String address) {
    final url = Uri.tryParse(address.trim());
    if (url == null || !(url.isScheme('http') || url.isScheme('https')) || url.host.isEmpty) {
      throw EngineError(EngineErrorKind.invalidUrl, 'Not a web address: $address');
    }
    return url;
  }

  final HttpClient client;
  final Uri url;
  Uri finalUrl;
  final String userAgent;
  final Duration readTimeout;
  final Map<String, String> extraHeaders = {};
  String? _basic;

  /// Most bytes to ask for in one request (null: up to the end of the file).
  int? maxRequest;

  /// Last byte a request starting at [start] asks for (null: to the end).
  int? rangeEnd(int start) => (maxRequest != null && maxRequest! > 0) ? start + maxRequest! - 1 : null;

  /// GET the last known final address; if that has expired, go back to the
  /// original address and follow its redirects again.
  Future<HttpResult> get({int? rangeStart, String? ifRange}) async {
    final target = finalUrl;
    final result = await _send(target, rangeStart, ifRange);
    if (target != url && const {401, 403, 404, 410}.contains(result.status)) {
      unawaited(discard(result.response));
      final fresh = await _send(url, rangeStart, ifRange);
      if (_ok(fresh.status)) {
        finalUrl = fresh.finalUrl;
      }
      return fresh;
    }
    if (_ok(result.status)) {
      finalUrl = result.finalUrl;
    }
    return result;
  }

  static bool _ok(int status) => status >= 200 && status < 300;

  Future<HttpResult> _send(Uri target, int? rangeStart, String? ifRange) async {
    final first = await _sendOnce(target, rangeStart, ifRange);
    final challenge = first.response.headers[HttpHeaders.wwwAuthenticateHeader]?.join(',') ?? '';
    if (first.status == 401 && _basic != null && challenge.toLowerCase().contains('basic')) {
      unawaited(discard(first.response));
      return _sendOnce(target, rangeStart, ifRange, auth: true);
    }
    return first;
  }

  Future<HttpResult> _sendOnce(Uri target, int? rangeStart, String? ifRange, {bool auth = false}) async {
    try {
      final request = await client.getUrl(target);
      request
        ..followRedirects = true
        ..maxRedirects = 10;
      final h = request.headers;
      h.set(HttpHeaders.userAgentHeader, userAgent);
      h.set(HttpHeaders.acceptEncodingHeader, 'identity');
      extraHeaders.forEach((k, v) {
        try {
          h.set(k, v);
        } on FormatException {
          // Skip headers the HTTP library won't send.
        }
      });
      if (rangeStart != null) {
        final end = rangeEnd(rangeStart);
        h.set(HttpHeaders.rangeHeader, end == null ? 'bytes=$rangeStart-' : 'bytes=$rangeStart-$end');
      }
      if (ifRange != null) {
        h.set(HttpHeaders.ifRangeHeader, ifRange);
      }
      if (auth && _basic != null) {
        h.set(HttpHeaders.authorizationHeader, _basic!);
      }
      final pending = request.close();
      final response = await pending.timeout(readTimeout, onTimeout: () {
        // Don't leave the late response's connection open.
        pending.then(discard, onError: (Object _) {});
        throw const EngineError.timeout();
      });
      var finalUrl = target;
      for (final r in response.redirects) {
        finalUrl = finalUrl.resolveUri(r.location);
      }
      return HttpResult(response, finalUrl);
    } on EngineError {
      rethrow;
    } on TimeoutException {
      throw const EngineError.timeout();
    } on SocketException catch (e) {
      throw EngineError.network(e.osError?.message ?? e.message);
    } on HandshakeException catch (e) {
      throw EngineError.network('secure connection failed (${e.message})');
    } on HttpException catch (e) {
      throw EngineError.network(e.message);
    } on IOException catch (e) {
      throw EngineError.network('$e');
    }
  }

  /// Closes a response we don't want the body of.
  static Future<void> discard(HttpClientResponse response) async {
    try {
      await response.listen(null).cancel();
    } catch (_) {
      // Already closed.
    }
  }
}

/// The parts of a response the engine cares about.
class ResponseMeta {
  ResponseMeta.from(HttpResult r)
      : status = r.status,
        finalUrl = r.finalUrl,
        contentLength = r.response.contentLength >= 0 ? r.response.contentLength : null,
        range = _range(r.response.headers),
        acceptRanges = (_header(r.response.headers, HttpHeaders.acceptRangesHeader) ?? '').toLowerCase() == 'bytes',
        etag = _header(r.response.headers, HttpHeaders.etagHeader),
        lastModified = _header(r.response.headers, HttpHeaders.lastModifiedHeader),
        contentType = _header(r.response.headers, HttpHeaders.contentTypeHeader),
        contentDisposition = _header(r.response.headers, 'content-disposition'),
        retryAfter = int.tryParse(_header(r.response.headers, HttpHeaders.retryAfterHeader) ?? '');

  final int status;
  final Uri finalUrl;
  final int? contentLength;

  /// From `Content-Range`: first byte, and total size if known.
  final (int, int?)? range;
  final bool acceptRanges;
  final String? etag;
  final String? lastModified;
  final String? contentType;
  final String? contentDisposition;
  final int? retryAfter;

  /// Size of the whole file, if the server said.
  int? get totalSize => switch (status) {
        206 => range?.$2,
        200 => contentLength,
        _ => null,
      };

  /// File offset of the body's first byte.
  int get bodyStart => status == 206 ? (range?.$1 ?? 0) : 0;

  /// A validator for `If-Range` (a strong ETag if there is one).
  static String? ifRangeValue(String? etag, String? lastModified) =>
      (etag != null && !etag.startsWith('W/')) ? etag : lastModified;

  static (int, int?)? _range(HttpHeaders h) {
    final v = _header(h, HttpHeaders.contentRangeHeader);
    return v == null ? null : parseContentRange(v);
  }

  /// A header as text. Servers often send raw UTF-8 file names, which arrive
  /// read as Latin-1; turn those back into the right characters.
  static String? _header(HttpHeaders h, String name) {
    final values = h[name];
    if (values == null || values.isEmpty) {
      return null;
    }
    var s = values.first.trim();
    if (s.isEmpty) {
      return null;
    }
    if (s.codeUnits.any((c) => c > 0x7F && c <= 0xFF)) {
      try {
        s = utf8.decode(latin1.encode(s));
      } on FormatException {
        // Really Latin-1.
      } on ArgumentError {
        // Contains characters beyond Latin-1.
      }
    }
    return s;
  }
}

/// `bytes 0-99/1000` → (0, 1000); `bytes 0-99/*` → (0, null).
(int, int?)? parseContentRange(String value) {
  final m = RegExp(r'^\s*bytes\s+(\d+)-\d+\s*/\s*(\d+|\*)\s*$', caseSensitive: false).firstMatch(value);
  if (m == null) {
    return null;
  }
  return (int.parse(m.group(1)!), int.tryParse(m.group(2)!));
}
