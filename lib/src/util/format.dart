/// `1.4 MB`, `820 KB`, `3 B`.
String formatBytes(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final digits = unit == 0 || value >= 100 ? 0 : 1;
  return '${value.toStringAsFixed(digits)} ${units[unit]}';
}

/// `2.3 MB/s`.
String formatSpeed(double bytesPerSecond) => '${formatBytes(bytesPerSecond.round())}/s';

/// `1h 4m`, `3m 12s`, `9s`.
String formatEta(Duration d) {
  if (d.inHours > 0) {
    return '${d.inHours}h ${d.inMinutes.remainder(60)}m';
  }
  if (d.inMinutes > 0) {
    return '${d.inMinutes}m ${d.inSeconds.remainder(60)}s';
  }
  return '${d.inSeconds}s';
}

/// The first web address in a piece of text ("Look at this https://youtu.be/x").
String? findLink(String text) {
  final match = RegExp(r'''https?://[^\s<>"']+''', caseSensitive: false).firstMatch(text);
  if (match == null) {
    return null;
  }
  // Drop punctuation that ends the sentence rather than the address.
  return match.group(0)!.replaceFirst(RegExp(r'[.,;:!?)\]]+$'), '');
}
