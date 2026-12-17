import 'dart:math' as math;

/// Marks a segment whose end is unknown (the server sent no size).
const int openEnd = 1 << 62;

/// Saved state of one segment: bytes `[start, end)`, of which `[start, written)` are on disk.
class SegState {
  const SegState(this.start, this.written, this.end);

  factory SegState.fromJson(List<dynamic> j) => SegState(j[0] as int, j[1] as int, j[2] as int);

  final int start;
  final int written;
  final int end;

  List<int> toJson() => [start, written, end];

  @override
  bool operator ==(Object other) =>
      other is SegState && other.start == start && other.written == written && other.end == end;

  @override
  int get hashCode => Object.hash(start, written, end);

  @override
  String toString() => 'SegState($start, $written, $end)';
}

/// One segment while downloading. A connection *claims* bytes as they arrive
/// and marks them *written* once they are on disk. Splitting uses `claimed`, so
/// it never takes bytes a connection already has; checkpoints use `written`, so
/// they never promise bytes that aren't on disk.
class Seg {
  Seg(this.id, this.start, int written, this.end)
      : claimed = written,
        written = written,
        sample = written;

  final int id;
  final int start;
  int end;
  int claimed;
  int written;
  bool busy = false;
  int failures = 0;

  /// When it may be retried, in [SegmentMap.now] microseconds.
  int? retryAt;
  String? lastError;
  int sample;
  double speed = 0;

  bool get done => end != openEnd && written >= end;
  int get remaining => end == openEnd ? 0 : math.max(0, end - claimed);
  bool get untouched => !busy && claimed == start && written == start;
}

/// Which byte ranges exist, who is downloading them, and how far each has got.
class SegmentMap {
  SegmentMap._(this.segs, this._nextId);

  factory SegmentMap.single(int end) => SegmentMap._([Seg(0, 0, 0, end)], 1);

  factory SegmentMap.fromStates(List<SegState> states) {
    final segs = <Seg>[
      for (var i = 0; i < states.length; i++)
        Seg(i, states[i].start, math.min(states[i].written, states[i].end), states[i].end),
    ]..sort((a, b) => a.start.compareTo(b.start));
    return SegmentMap._(segs, segs.length);
  }

  static final Stopwatch _clock = Stopwatch()..start();

  /// Monotonic time in microseconds, for retry schedules.
  static int get now => _clock.elapsedMicroseconds;

  final List<Seg> segs; // sorted by start
  int _nextId;

  Seg? byId(int id) {
    for (final s in segs) {
      if (s.id == id) {
        return s;
      }
    }
    return null;
  }

  int get writtenTotal => segs.fold(0, (sum, s) => sum + (s.written - s.start));
  int get receivedTotal => segs.fold(0, (sum, s) => sum + (s.claimed - s.start));
  bool get allDone => segs.isNotEmpty && segs.every((s) => s.done);
  int get activeWorkers => segs.where((s) => s.busy).length;

  /// Compact snapshot for checkpoints: neighbours merge when the earlier one is complete.
  List<SegState> snapshot() {
    final out = <SegState>[];
    for (final s in segs) {
      if (out.isNotEmpty && out.last.end == s.start && out.last.written == out.last.end) {
        final last = out.removeLast();
        out.add(SegState(last.start, s.written, s.end));
        continue;
      }
      out.add(SegState(s.start, s.written, s.end));
    }
    return out;
  }

  /// An idle, unfinished segment that may start now: the one with the most bytes left.
  int? readyIdle(int now) {
    Seg? best;
    for (final s in segs) {
      if (s.busy || s.done || (s.retryAt != null && s.retryAt! > now)) {
        continue;
      }
      if (best == null || _left(s) > _left(best)) {
        best = s;
      }
    }
    return best?.id;
  }

  static int _left(Seg s) => s.end == openEnd ? openEnd : s.end - s.claimed;

  /// When the next idle segment becomes ready for a retry.
  int? nextRetry() {
    int? next;
    for (final s in segs) {
      if (!s.busy && !s.done && s.retryAt != null && (next == null || s.retryAt! < next)) {
        next = s.retryAt;
      }
    }
    return next;
  }

  /// Splits the busy segment with the most bytes left. Returns the new segment's id.
  int? splitLargest(int minSegment) {
    var index = -1;
    for (var i = 0; i < segs.length; i++) {
      final s = segs[i];
      if (s.busy && s.end != openEnd && (index < 0 || s.remaining > segs[index].remaining)) {
        index = i;
      }
    }
    if (index < 0) {
      return null;
    }
    final s = segs[index];
    final rem = s.remaining;
    if (rem < math.max(minSegment * 2, 2)) {
      return null;
    }
    var mid = (s.claimed + rem ~/ 2) & ~4095; // keep writes page-aligned
    if (mid <= s.claimed) {
      mid = s.claimed + rem ~/ 2;
    }
    final end = s.end;
    s.end = mid;
    final id = _nextId++;
    segs.insert(index + 1, Seg(id, mid, mid, end));
    return id;
  }

  /// For a connection that reached the end of its segment: if the next segment
  /// hasn't started, take it over so the open connection keeps going.
  bool tryAbsorbNext(int id) {
    final i = segs.indexWhere((s) => s.id == id);
    if (i < 0 || i + 1 >= segs.length) {
      return false;
    }
    final next = segs[i + 1];
    if (next.start == segs[i].end && next.untouched) {
      segs[i].end = next.end;
      segs.removeAt(i + 1);
      return true;
    }
    return false;
  }

  /// Gives a segment that never got going back to the busy segment before it.
  bool mergeIntoPrev(int id) {
    final i = segs.indexWhere((s) => s.id == id);
    if (i <= 0 || !segs[i].untouched) {
      return false;
    }
    final prev = segs[i - 1];
    if (prev.end != segs[i].start || !prev.busy) {
      return false;
    }
    prev.end = segs[i].end;
    segs.removeAt(i);
    return true;
  }
}
