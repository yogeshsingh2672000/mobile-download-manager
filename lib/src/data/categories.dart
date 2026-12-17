import '../engine/names.dart';

/// What kind of file a download is, from its extension.
enum FileCategory {
  video('Videos'),
  audio('Music'),
  image('Pictures'),
  document('Documents'),
  archive('Compressed'),
  app('Apps'),
  other('Other');

  const FileCategory(this.label);

  final String label;
}

const Map<FileCategory, Set<String>> _extensions = {
  FileCategory.video: {'mp4', 'mkv', 'webm', 'mov', 'avi', 'flv', 'm4v', '3gp', 'ts', 'wmv', 'mpg', 'mpeg'},
  FileCategory.audio: {'mp3', 'm4a', 'aac', 'ogg', 'opus', 'wav', 'flac', 'wma', 'amr'},
  FileCategory.image: {'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'bmp', 'svg'},
  FileCategory.document: {'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'txt', 'epub', 'csv', 'odt', 'rtf'},
  FileCategory.archive: {'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'iso'},
  FileCategory.app: {'apk', 'xapk', 'apks', 'ipa', 'exe', 'msi', 'dmg', 'deb'},
};

FileCategory categoryOf(String fileName) {
  final ext = splitExtension(fileName).$2?.toLowerCase();
  if (ext == null) {
    return FileCategory.other;
  }
  for (final entry in _extensions.entries) {
    if (entry.value.contains(ext)) {
      return entry.key;
    }
  }
  return FileCategory.other;
}

/// A MIME type for opening or sharing a file.
String mimeOf(String fileName) {
  final ext = splitExtension(fileName).$2?.toLowerCase();
  return switch (ext) {
    'mp4' || 'm4v' => 'video/mp4',
    'mkv' => 'video/x-matroska',
    'webm' => 'video/webm',
    'mov' => 'video/quicktime',
    '3gp' => 'video/3gpp',
    'ts' => 'video/mp2t',
    'mp3' => 'audio/mpeg',
    'm4a' => 'audio/mp4',
    'aac' => 'audio/aac',
    'ogg' => 'audio/ogg',
    'opus' => 'audio/opus',
    'wav' => 'audio/wav',
    'flac' => 'audio/flac',
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'pdf' => 'application/pdf',
    'txt' => 'text/plain',
    'zip' => 'application/zip',
    'apk' => 'application/vnd.android.package-archive',
    _ => '*/*',
  };
}
