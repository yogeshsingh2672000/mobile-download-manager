/// The user's settings.
class Settings {
  Settings({
    this.maxConnections = 8,
    this.maxSimultaneous = 3,
    this.speedLimitKBps = 0,
    this.theme = 'system',
    this.lastYtdlpUpdate = 0,
  });

  factory Settings.fromJson(Map<String, dynamic> j) => Settings(
        maxConnections: (j['maxConnections'] as int? ?? 8).clamp(1, 32),
        maxSimultaneous: (j['maxSimultaneous'] as int? ?? 3).clamp(1, 10),
        speedLimitKBps: (j['speedLimitKBps'] as int? ?? 0).clamp(0, 1 << 30),
        theme: j['theme'] as String? ?? 'system',
        lastYtdlpUpdate: j['lastYtdlpUpdate'] as int? ?? 0,
      );

  /// Connections per download.
  int maxConnections;

  /// Downloads running at the same time; the rest wait in the queue.
  int maxSimultaneous;

  /// Overall speed limit in KB/s; 0 means unlimited.
  int speedLimitKBps;

  /// 'system', 'light' or 'dark'.
  String theme;

  /// When yt-dlp was last updated (milliseconds since 1970); it updates weekly.
  int lastYtdlpUpdate;

  int get speedLimitBytes => speedLimitKBps * 1024;

  Map<String, dynamic> toJson() => {
        'maxConnections': maxConnections,
        'maxSimultaneous': maxSimultaneous,
        'speedLimitKBps': speedLimitKBps,
        'theme': theme,
        'lastYtdlpUpdate': lastYtdlpUpdate,
      };
}
