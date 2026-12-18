/// The site a host belongs to, near enough: "player.example.com" →
/// "example.com", "www.bbc.co.uk" → "bbc.co.uk".
String siteOf(String host) {
  if (_isIp(host)) {
    return host;
  }
  final labels = host.toLowerCase().split('.').where((l) => l.isNotEmpty).toList();
  if (labels.length <= 2) {
    return labels.join('.');
  }
  // Country endings with a second level in front: co.uk, com.au, co.in, gov.in…
  const secondLevel = {'co', 'com', 'net', 'org', 'gov', 'ac', 'edu', 'ne', 'or', 'go'};
  final short = labels.last.length == 2 && secondLevel.contains(labels[labels.length - 2]);
  return labels.sublist(labels.length - (short ? 3 : 2)).join('.');
}

bool _isIp(String host) => host.contains(':') || RegExp(r'^[\d.]+$').hasMatch(host);
