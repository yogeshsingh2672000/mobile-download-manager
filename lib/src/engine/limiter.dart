import 'dart:math' as math;

/// Token-bucket speed limiter, shared by every connection that uses it.
///
/// Connections take tokens after data arrives. If the bucket goes into debt they
/// wait it off, and not reading makes TCP slow the server down.
class RateLimiter {
  RateLimiter([int bytesPerSecond = 0]) : _rate = bytesPerSecond;

  final Stopwatch _clock = Stopwatch()..start();
  int _rate;
  double _tokens = 0;
  int _last = 0;

  /// Bytes per second; 0 means unlimited.
  int get rate => _rate;

  set rate(int bytesPerSecond) {
    _rate = bytesPerSecond;
    _tokens = 0;
    _last = _clock.elapsedMicroseconds;
  }

  /// Accounts for [bytes], waiting when over the limit.
  Future<void> take(int bytes) async {
    if (_rate <= 0) {
      return;
    }
    final now = _clock.elapsedMicroseconds;
    final rate = _rate.toDouble();
    // Allow short bursts of about 100 ms worth of data.
    final cap = math.max(rate * 0.1, 16 * 1024.0);
    _tokens = math.min(_tokens + (now - _last) / 1e6 * rate, cap);
    _last = now;
    _tokens -= bytes;
    if (_tokens < 0) {
      await Future<void>.delayed(Duration(microseconds: (-_tokens / rate * 1e6).round()));
    }
  }
}
