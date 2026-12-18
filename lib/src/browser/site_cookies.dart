import 'dart:io';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'site.dart';

/// Some sites (Vimeo, Reddit, Instagram…) only show videos to logged-in
/// users. After logging in once in MDM's browser, its cookies for the site
/// are handed to yt-dlp in a cookies.txt file. Null when the browser has none.
///
/// The file holds a login, so the caller deletes it when yt-dlp is done.
Future<String?> writeSiteCookies(String url, String dir) async {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) {
    return null;
  }
  final site = siteOf(uri.host);
  final cookies = <String, String>{};
  // Android's cookie store answers per address, without domains: ask for the
  // site's usual addresses and treat every cookie as the whole site's.
  for (final address in {'https://${uri.host}/', 'https://$site/', 'https://www.$site/'}) {
    try {
      for (final c in await CookieManager.instance().getCookies(url: WebUri(address))) {
        cookies[c.name] = '${c.value ?? ''}';
      }
    } on Exception {
      // No cookie store (tests, or the browser never opened): nothing to add.
    }
  }
  if (cookies.isEmpty) {
    return null;
  }
  final expires = DateTime.now().add(const Duration(days: 30)).millisecondsSinceEpoch ~/ 1000;
  // A site's cookies cover its subdomains; a number address or a one-word
  // host (localhost) only itself.
  final exact = !site.contains('.') || RegExp(r'^[\d.]+$|:').hasMatch(site);
  final domain = exact ? site : '.$site';
  final lines = [
    '# Netscape HTTP Cookie File',
    for (final e in cookies.entries) [domain, exact ? 'FALSE' : 'TRUE', '/', 'FALSE', '$expires', e.key, e.value].join('\t'),
  ];
  await Directory(dir).create(recursive: true);
  final file = File('$dir${Platform.pathSeparator}cookies-${DateTime.now().microsecondsSinceEpoch}.txt');
  await file.writeAsString('${lines.join('\n')}\n');
  return file.path;
}

/// yt-dlp's answer when a site wants a login (it always suggests --cookies).
bool needsLogin(String message) {
  final m = message.toLowerCase();
  return m.contains('--cookies') ||
      m.contains('logged-in') ||
      m.contains('login required') ||
      m.contains('authentication is required') ||
      m.contains('registered users') ||
      m.contains('http error 401');
}
