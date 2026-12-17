import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'errors.dart';
import 'http_session.dart';
import 'limiter.dart';
import 'models.dart';
import 'names.dart';
import 'segments.dart';

/// Bytes a connection collects before writing them to storage.
const int _flushBytes = 512 * 1024;

/// One running download. Listen to [events] right after starting it; wait on [done].
///
/// It probes the server, creates one pre-sized file, splits the work across
/// connections (splitting the biggest remaining piece whenever a connection is
/// free), and reacts to their results: retries with backoff, fewer connections
/// for servers that refuse more, one connection for servers without ranges, and
/// a fresh start when the file changed on the server.
class DownloadTask {
  DownloadTask(this._engine, this._request, Checkpoint? resume)
      : _resume = resume,
        _local = RateLimiter(_request.speedLimit),
        _maxConnections = _request.maxConnections.clamp(1, 32),
        _dir = resume?.dir ?? _request.dir,
        _forcedName = _request.fileName == null ? null : sanitizeFileName(_request.fileName!) {
    Future<void>(_run);
  }

  final DownloadEngineCore _engine;
  final DownloadRequest _request;
  final RateLimiter _local;
  final String? _forcedName;
  final StreamController<DownloadEvent> _events = StreamController<DownloadEvent>.broadcast();
  final Completer<DownloadOutcome> _done = Completer<DownloadOutcome>();

  Checkpoint? _resume;
  int _maxConnections;
  final String _dir;
  late HttpSession _http;

  // Commands.
  bool _pauseRequested = false;
  bool? _cancelDeletePartial;

  // Per-session state.
  String? _name;
  int? _size;
  bool _resumable = false;
  bool _canSplit = false;
  bool _accept200 = false;
  String? _etag;
  String? _lastModified;
  String? _contentType;
  SegmentMap _map = SegmentMap.single(openEnd);
  RandomAccessFile? _file;
  Future<void> _writeChain = Future<void>.value();
  int _active = 0;
  int _serverLimit = 1 << 30;
  final List<Future<void>> _workers = [];
  final List<_WorkerExit> _inbox = [];
  Completer<void> _stop = Completer<void>();
  double _speed = 0;
  int _lastReceived = 0;
  final Stopwatch _tickClock = Stopwatch();
  final Stopwatch _checkpointClock = Stopwatch();

  // Wake-up signal for the coordinator loop.
  bool _signalled = false;
  Completer<void>? _wake;

  Stream<DownloadEvent> get events => _events.stream;
  Future<DownloadOutcome> get done => _done.future;

  /// Stops and keeps what has been downloaded; [done] completes with [DownloadPaused].
  void pause() {
    _pauseRequested = true;
    _signal();
  }

  /// Stops and forgets the download; [done] completes with [DownloadCancelled].
  void cancel({bool deletePartial = true}) {
    _cancelDeletePartial = deletePartial;
    _signal();
  }

  /// Bytes per second for this download; 0 means unlimited.
  set speedLimit(int bytesPerSecond) => _local.rate = bytesPerSecond;

  set maxConnections(int n) {
    _maxConnections = n.clamp(1, 32);
    _signal();
  }

  void _signal() {
    _signalled = true;
    final w = _wake;
    _wake = null;
    w?.complete();
  }

  /// Waits for any signal (command, connection result, tick) or until [untilMicros].
  Future<void> _waitForSignal(int? untilMicros) async {
    if (_signalled) {
      _signalled = false;
      return;
    }
    final wake = _wake = Completer<void>();
    Timer? timer;
    if (untilMicros != null) {
      timer = Timer(Duration(microseconds: math.max(0, untilMicros - SegmentMap.now)), _signal);
    }
    await wake.future;
    timer?.cancel();
    _signalled = false;
  }

  void _emit(DownloadEvent e) {
    if (!_events.isClosed) {
      _events.add(e);
    }
  }

  void _log(String message) => _emit(DownloadLog(message));

  Future<void> _run() async {
    DownloadOutcome outcome;
    try {
      _http = HttpSession(
        client: _engine.client,
        url: HttpSession.parseUrl(_request.url),
        userAgent: _request.userAgent ?? _engine.config.userAgent,
        readTimeout: _engine.config.readTimeout,
        maxRequest: _request.requestLimit,
        headers: _request.headers,
        referrer: _request.referrer,
        cookies: _request.cookies,
      );
      final cp = _resume;
      if (cp != null) {
        _name = cp.fileName;
        final saved = Uri.tryParse(cp.finalUrl);
        if (saved != null) {
          _http.finalUrl = saved;
        }
      }
      outcome = await _runSessions();
    } on EngineError catch (e) {
      outcome = DownloadFailed(e, _resume);
    } catch (e) {
      // A bug, not a download problem: stop cleanly and keep what we have.
      Checkpoint? cp;
      try {
        await _stopWorkers();
        cp = _checkpoint();
      } catch (_) {
        cp = _resume;
      }
      outcome = DownloadFailed(EngineError(EngineErrorKind.disk, 'Unexpected error: $e'), cp);
    }
    await _closeFile();
    _done.complete(outcome);
    await _events.close();
  }

  Future<DownloadOutcome> _runSessions() async {
    var restarts = 0;
    while (true) {
      final end = await _session();
      if (end is _Finished) {
        return end.outcome;
      }
      final reason = (end as _Restart).reason;
      restarts++;
      if (restarts > 3) {
        return const DownloadFailed(EngineError.fileChanged(), null);
      }
      _log('Starting over from the beginning: $reason');
      _emit(DownloadRestarted(reason));
      _resume = null;
    }
  }

  void _resetSession() {
    _stop = Completer<void>();
    _active = 0;
    _workers.clear();
    _inbox.clear();
    _serverLimit = 1 << 30;
    _map = SegmentMap.single(openEnd);
    _speed = 0;
    _lastReceived = 0;
  }

  Future<_End> _session() async {
    _resetSession();
    try {
      final cp = _resume;
      HttpResult first;
      ResponseMeta meta;
      if (cp != null && cp.resumable && File(cp.partFilePath).existsSync()) {
        final map = SegmentMap.fromStates(cp.segments);
        _size = cp.size;
        if (map.allDone) {
          // Stopped after the last byte but before the rename.
          _map = map;
          return await _finish();
        }
        final unfinished = map.segs.where((s) => !s.done);
        final start = unfinished.isEmpty ? (cp.size ?? 0) : unfinished.first.written;
        (first, meta) = await _probe(start, ResponseMeta.ifRangeValue(cp.etag, cp.lastModified));
        final valid = meta.status == 206 && meta.bodyStart == start && meta.totalSize == cp.size;
        if (!valid) {
          unawaited(HttpSession.discard(first.response));
          return _Restart(meta.status == 200
              ? 'the server sent the whole file instead of the rest (it changed, or it cannot resume)'
              : 'the file size changed on the server');
        }
        try {
          _file = await File(cp.partFilePath).open(mode: FileMode.append);
          if (cp.size != null && await _file!.length() != cp.size) {
            await _file!.truncate(cp.size!);
          }
        } on FileSystemException catch (e) {
          unawaited(HttpSession.discard(first.response));
          return _Restart('could not open the partial file (${e.message})');
        }
        _resumable = true;
        _canSplit = cp.size != null;
        _accept200 = false;
        _etag = cp.etag;
        _lastModified = cp.lastModified;
        _contentType = cp.contentType;
        _map = map;
        _lastReceived = map.receivedTotal;
      } else {
        (first, meta) = await _probe(0, null);
        _size = meta.totalSize;
        _resumable = meta.status == 206;
        _canSplit = _size != null && (meta.status == 206 || meta.acceptRanges);
        _accept200 = !_canSplit;
        _etag = meta.etag;
        _lastModified = meta.lastModified;
        _contentType = meta.contentType;
        if (_name == null) {
          final name = _forcedName ??
              resolveFileName(
                contentDisposition: meta.contentDisposition,
                finalUrl: meta.finalUrl,
                originalUrl: _http.url,
                contentType: meta.contentType,
              );
          await Directory(_dir).create(recursive: true);
          _name = _request.overwrite ? name : uniqueFileName(_dir, name);
        }
        final size = _size;
        final freeSpace = _engine.config.freeSpace;
        if (size != null && freeSpace != null) {
          final available = await freeSpace(_dir);
          if (available != null && available < size) {
            unawaited(HttpSession.discard(first.response));
            return _Finished(DownloadFailed(
              EngineError(EngineErrorKind.diskFull,
                  'Not enough free space: needs ${_mb(size)}, only ${_mb(available)} free.'),
              null,
            ));
          }
        }
        try {
          await Directory(_dir).create(recursive: true);
          _file = await File(partPath(_dir, _name!)).open(mode: FileMode.write);
          if (size != null) {
            await _file!.truncate(size);
          }
        } on FileSystemException catch (e) {
          unawaited(HttpSession.discard(first.response));
          return _Finished(DownloadFailed(EngineError.disk(e.message), null));
        }
        _map = SegmentMap.single(size ?? openEnd);
      }

      _emit(DownloadStarted(FileInfo(
        fileName: _name ?? '',
        dir: _dir,
        size: _size,
        resumable: _resumable,
        finalUrl: _http.finalUrl.toString(),
        contentType: _contentType,
        etag: _etag,
        lastModified: _lastModified,
      )));

      // The probe's response becomes the first connection.
      final bodyStart = meta.bodyStart;
      Seg? firstSeg;
      for (final s in _map.segs) {
        if (!s.done && s.claimed == bodyStart) {
          firstSeg = s;
          break;
        }
      }
      firstSeg ??= _map.segs.isEmpty ? null : _map.segs.first;
      if (firstSeg != null) {
        _spawnWorker(firstSeg.id, (first, bodyStart));
      } else {
        unawaited(HttpSession.discard(first.response));
      }
      _tickClock
        ..reset()
        ..start();
      _checkpointClock
        ..reset()
        ..start();
      return await _mainLoop();
    } on _EndSignal catch (e) {
      await _stopWorkers();
      await _closeFile();
      if (e.deletePartial) {
        await _deletePartial();
      }
      return e.end;
    }
  }

  static String _mb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  /// Handles a command while no connection is running; throws to end the session.
  void _checkIdleCommands() {
    final delete = _cancelDeletePartial;
    if (delete != null) {
      throw _EndSignal(_Finished(const DownloadCancelled()), deletePartial: delete);
    }
    if (_pauseRequested) {
      throw _EndSignal(_Finished(DownloadPaused(_checkpoint())));
    }
  }

  /// Waits for [work], unless a pause or cancel comes first.
  Future<T> _unlessStopped<T>(Future<T> work, {void Function(T late)? cleanup}) async {
    while (true) {
      _checkIdleCommands();
      Object? result = _noResult;
      final w = _wake = Completer<void>();
      await Future.any<void>([
        work.then((v) {
          result = v;
        }),
        w.future,
      ]);
      if (!identical(result, _noResult)) {
        return result as T;
      }
      _signalled = false;
      if (_cancelDeletePartial != null || _pauseRequested) {
        if (cleanup != null) {
          work.then(cleanup, onError: (Object _) {});
        } else {
          work.ignore();
        }
        _checkIdleCommands();
      }
    }
  }

  Duration _backoff(int failures) {
    final base = _engine.config.retryDelay;
    final d = base * (1 << math.min(math.max(failures - 1, 0), 5));
    return d > const Duration(seconds: 30) ? const Duration(seconds: 30) : d;
  }

  /// The first request of a session; its body also feeds the first connection.
  Future<(HttpResult, ResponseMeta)> _probe(int start, String? ifRange) async {
    var failures = 0;
    while (true) {
      _Failure failure;
      try {
        var result = await _unlessStopped(
          _http.get(rangeStart: start, ifRange: ifRange),
          cleanup: (r) => HttpSession.discard(r.response),
        );
        // Empty files answer `bytes=0-` with 416: ask again without a range.
        if (start == 0 && result.status == 416) {
          unawaited(HttpSession.discard(result.response));
          result = await _unlessStopped(_http.get(), cleanup: (r) => HttpSession.discard(r.response));
        }
        final meta = ResponseMeta.from(result);
        final f = _statusFailure(meta, extraConnection: false);
        if (f == null) {
          return (result, meta);
        }
        unawaited(HttpSession.discard(result.response));
        failure = f;
      } on EngineError catch (e) {
        failure = _Failure(_FailKind.transient, e);
      }
      switch (failure.kind) {
        case _FailKind.fatal:
          throw _EndSignal(_Finished(DownloadFailed(failure.error, _checkpoint())));
        case _FailKind.changed:
          throw _EndSignal(_Restart('the server rejected the saved range'));
        case _FailKind.transient || _FailKind.busy || _FailKind.rangeUnsupported:
          failures++;
          if (failures > _engine.config.maxRetries) {
            throw _EndSignal(_Finished(DownloadFailed(
              EngineError(EngineErrorKind.tooManyRetries, 'Gave up after $failures tries: ${failure.error}'),
              _checkpoint(),
            )));
          }
          final wait = failure.retryAfter ?? _backoff(failures);
          _log('${failure.error} Retrying in ${wait.inSeconds} s.');
          await _unlessStopped(Future<void>.delayed(wait));
      }
    }
  }

  Checkpoint? _checkpoint() {
    final name = _name;
    if (name == null) {
      return null;
    }
    if (_file == null) {
      // Nothing of this session is on disk: the saved checkpoint still holds.
      return _resume;
    }
    return Checkpoint(
      url: _http.url.toString(),
      finalUrl: _http.finalUrl.toString(),
      fileName: name,
      dir: _dir,
      size: _size,
      resumable: _resumable,
      etag: _etag,
      lastModified: _lastModified,
      contentType: _contentType,
      segments: _map.snapshot(),
    );
  }

  void _spawnWorker(int segId, (HttpResult, int)? initial) {
    final seg = _map.byId(segId);
    if (seg == null || _file == null) {
      if (initial != null) {
        unawaited(HttpSession.discard(initial.$1.response));
      }
      return;
    }
    final busy = _map.activeWorkers > 0;
    seg
      ..busy = true
      ..retryAt = null;
    _active++;
    final worker = _Worker(this, segId, extraConnection: initial == null && busy);
    late final Future<void> run;
    run = worker.run(initial).then((exit) {
      _workers.remove(run);
      _inbox.add(_WorkerExit(segId, exit));
      _signal();
    });
    _workers.add(run);
  }

  void _trySpawn() {
    final limit = math.max(1, math.min(_maxConnections, math.min(_serverLimit, _engine.config.perServerLimit ?? 1 << 30)));
    while (_active < limit) {
      final id = _map.readyIdle(SegmentMap.now) ?? (_canSplit ? _map.splitLargest(_engine.config.minSegmentSize) : null);
      if (id == null) {
        break;
      }
      _spawnWorker(id, null);
    }
  }

  /// Reacts to a connection ending. Returns an end when the session must stop.
  _End? _onWorkerExit(_WorkerExit msg) {
    _active = math.max(0, _active - 1);
    final seg = _map.byId(msg.segId);
    if (seg == null) {
      return null;
    }
    seg.busy = false;
    final exit = msg.exit;
    switch (exit) {
      case _Done():
        if (seg.end == openEnd) {
          seg.end = seg.written;
          _size = seg.end;
        }
        seg.failures = 0;
        return null;
      case _Stopped():
        return null;
      case _Failed(:final failure):
        final err = failure.error.message;
        seg.lastError = err;
        switch (failure.kind) {
          case _FailKind.fatal:
            return _Finished(DownloadFailed(failure.error, _checkpoint()));
          case _FailKind.changed:
            return const _Restart('the file changed on the server');
          case _FailKind.rangeUnsupported:
            _resumable = false;
            _canSplit = false;
            _accept200 = true;
            _serverLimit = 1;
            seg.retryAt = SegmentMap.now + 200000;
            _map.mergeIntoPrev(msg.segId);
            _log('The server ignores ranges: using one connection.');
            return null;
          case _FailKind.busy when _active > 0:
            // Too many connections for this server: stay at what works.
            _serverLimit = _active;
            seg.retryAt = SegmentMap.now + (failure.retryAfter ?? const Duration(seconds: 2)).inMicroseconds;
            _map.mergeIntoPrev(msg.segId);
            _log('The server refused another connection ($err); using $_active.');
            return null;
          case _FailKind.busy || _FailKind.transient:
            seg.failures++;
            if (seg.failures > _engine.config.maxRetries) {
              return _Finished(DownloadFailed(
                EngineError(EngineErrorKind.tooManyRetries, 'Gave up after ${seg.failures} tries: $err'),
                _checkpoint(),
              ));
            }
            final wait = failure.retryAfter ?? _backoff(seg.failures);
            seg.retryAt = SegmentMap.now + wait.inMicroseconds;
            final received = seg.claimed - seg.start;
            _map.mergeIntoPrev(msg.segId);
            _log('A connection failed after $received bytes ($err). Retry ${seg.failures} in ${wait.inSeconds} s.');
            return null;
        }
    }
  }

  DownloadProgress _progress() {
    final dt = math.max(_tickClock.elapsedMicroseconds / 1e6, 0.001);
    _tickClock
      ..reset()
      ..start();
    final received = _map.receivedTotal;
    final inst = math.max(0, received - _lastReceived) / dt;
    _lastReceived = received;
    // Smoothing with a time constant of about 2 s.
    final a = math.min(dt / 2, 1.0);
    _speed = _speed == 0 ? inst : _speed + a * (inst - _speed);
    final connections = <ConnectionInfo>[];
    for (final s in _map.segs) {
      final segInst = math.max(0, s.claimed - s.sample) / dt;
      s.sample = s.claimed;
      s.speed = s.speed == 0 ? segInst : s.speed + a * (segInst - s.speed);
      if (s.busy) {
        connections.add(ConnectionInfo(
          start: s.start,
          received: s.claimed - s.start,
          end: s.end == openEnd ? null : s.end,
          speed: s.speed,
        ));
      }
    }
    final size = _size;
    final downloaded = math.max(_map.writtenTotal, size == null ? received : math.min(received, size));
    final eta = (size != null && _speed > 1)
        ? Duration(microseconds: (math.max(0, size - received) / _speed * 1e6).round())
        : null;
    return DownloadProgress(
      downloaded: downloaded,
      size: size,
      speed: _speed,
      eta: eta,
      connections: connections,
      segments: _map.snapshot(),
    );
  }

  /// Runs [op] on the file after every operation queued before it. A file
  /// allows only one pending operation, so writes, flushes and the final close
  /// all go through this one queue.
  Future<void> _fileOp(Future<void> Function(RandomAccessFile file) op) {
    final file = _file;
    if (file == null) {
      return Future<void>.error(const EngineError.disk('the file is closed'));
    }
    final next = _writeChain.then((_) => op(file));
    _writeChain = next.catchError((Object _) {});
    return next;
  }

  /// Writes [data] at [offset].
  Future<void> _writeAt(int offset, Uint8List data) => _fileOp((f) async {
        await f.setPosition(offset);
        await f.writeFrom(data);
      });

  /// Flushes data to storage, then publishes a checkpoint (in that order, so a
  /// checkpoint never claims bytes that aren't stored).
  Future<void> _saveCheckpoint() async {
    if (_file == null) {
      return;
    }
    final cp = _checkpoint();
    try {
      await _fileOp((f) async {
        await f.flush();
      });
    } on FileSystemException {
      // Reported by the next write.
    } on EngineError {
      // The file was closed meanwhile.
    }
    if (cp != null) {
      _emit(DownloadCheckpointed(cp));
    }
    _checkpointClock
      ..reset()
      ..start();
  }

  /// Stops every connection and waits until they have written what they have.
  Future<void> _stopWorkers() async {
    if (!_stop.isCompleted) {
      _stop.complete();
    }
    while (_workers.isNotEmpty) {
      await Future.wait(List<Future<void>>.of(_workers));
    }
    for (final s in _map.segs) {
      s.busy = false;
    }
    _inbox.clear();
    _active = 0;
  }

  Future<void> _closeFile() async {
    if (_file == null) {
      return;
    }
    final closing = _fileOp((f) => f.close());
    _file = null;
    try {
      await closing;
    } on FileSystemException {
      // Nothing more to do.
    }
  }

  Future<void> _deletePartial() async {
    final name = _name;
    if (name != null) {
      try {
        await File(partPath(_dir, name)).delete();
      } on FileSystemException {
        // Already gone.
      }
    }
  }

  Future<_End> _finish() async {
    await _stopWorkers();
    final name = _name ?? 'download';
    final size = _size ?? _map.writtenTotal;
    await _closeFile();
    try {
      final part = File(partPath(_dir, name));
      if (await part.length() != size) {
        final f = await part.open(mode: FileMode.append);
        await f.truncate(size);
        await f.close();
      }
      var finalName = name;
      if (File(joinPath(_dir, name)).existsSync()) {
        if (_request.overwrite) {
          await File(joinPath(_dir, name)).delete();
        } else {
          finalName = uniqueFileName(_dir, name);
        }
      }
      final path = joinPath(_dir, finalName);
      await part.rename(path);
      return _Finished(DownloadCompleted(path, size));
    } on FileSystemException catch (e) {
      return _Finished(DownloadFailed(EngineError.disk(e.message), null));
    }
  }

  Future<_End> _mainLoop() async {
    var tickDue = false;
    final ticker = Timer.periodic(const Duration(milliseconds: 500), (_) {
      tickDue = true;
      _signal();
    });
    try {
      while (true) {
        if (_map.allDone) {
          _emit(DownloadProgressed(_progress()));
          return await _finish();
        }
        _trySpawn();
        if (_active == 0 && _map.nextRetry() == null && _map.readyIdle(SegmentMap.now) == null) {
          return _Finished(DownloadFailed(
            const EngineError(EngineErrorKind.tooManyRetries, 'No connection could continue.'),
            _checkpoint(),
          ));
        }
        await _waitForSignal(_map.nextRetry());

        final delete = _cancelDeletePartial;
        if (delete != null) {
          await _stopWorkers();
          await _closeFile();
          if (delete) {
            await _deletePartial();
          }
          return const _Finished(DownloadCancelled());
        }
        if (_pauseRequested) {
          await _stopWorkers();
          await _saveCheckpoint();
          final cp = _checkpoint();
          await _closeFile();
          return _Finished(DownloadPaused(cp));
        }
        while (_inbox.isNotEmpty) {
          final end = _onWorkerExit(_inbox.removeAt(0));
          if (end != null) {
            await _stopWorkers();
            if (end is _Finished && end.outcome is DownloadFailed) {
              await _saveCheckpoint();
            }
            await _closeFile();
            return end;
          }
        }
        if (tickDue) {
          tickDue = false;
          _emit(DownloadProgressed(_progress()));
          if (_checkpointClock.elapsed >= _engine.config.checkpointInterval) {
            await _saveCheckpoint();
          }
        }
      }
    } finally {
      ticker.cancel();
    }
  }

  /// Turns an HTTP status into a failure (null: fine).
  static _Failure? _statusFailure(ResponseMeta meta, {required bool extraConnection}) {
    final s = meta.status;
    if (s >= 200 && s < 300) {
      return null;
    }
    final retryAfter = meta.retryAfter == null ? null : Duration(seconds: math.min(meta.retryAfter!, 120));
    final error = EngineError.http(s);
    final kind = switch (s) {
      401 => _FailKind.fatal,
      403 || 410 when extraConnection => _FailKind.busy,
      403 || 410 || 404 => _FailKind.fatal,
      416 => _FailKind.changed,
      429 || 503 => _FailKind.busy,
      408 || >= 500 && < 600 => _FailKind.transient,
      _ => _FailKind.fatal,
    };
    return _Failure(kind, error, retryAfter: retryAfter);
  }
}

/// The parts of the engine a task needs.
abstract interface class DownloadEngineCore {
  HttpClient get client;
  EngineConfig get config;
  RateLimiter get globalLimiter;
}

const Object _noResult = Object();

// ───────────────────────────── connection results ─────────────────────────────

enum _FailKind {
  /// Network hiccup, 5xx, timeout: retry with backoff.
  transient,

  /// The server refuses another connection (429/503, or 403 on an extra connection).
  busy,

  /// The server ignored our Range header.
  rangeUnsupported,

  /// The file on the server is not the one we started with.
  changed,

  /// Pointless to retry.
  fatal,
}

class _Failure {
  const _Failure(this.kind, this.error, {this.retryAfter});

  final _FailKind kind;
  final EngineError error;
  final Duration? retryAfter;
}

sealed class _Exit {
  const _Exit();
}

class _Done extends _Exit {
  const _Done();
}

class _Stopped extends _Exit {
  const _Stopped();
}

class _Failed extends _Exit {
  const _Failed(this.failure);
  final _Failure failure;
}

class _WorkerExit {
  const _WorkerExit(this.segId, this.exit);
  final int segId;
  final _Exit exit;
}

sealed class _End {
  const _End();
}

class _Finished extends _End {
  const _Finished(this.outcome);
  final DownloadOutcome outcome;
}

class _Restart extends _End {
  const _Restart(this.reason);
  final String reason;
}

class _EndSignal implements Exception {
  _EndSignal(this.end, {this.deletePartial = false});
  final _End end;
  final bool deletePartial;
}

// ───────────────────────────── one connection ─────────────────────────────

class _Worker {
  _Worker(this.task, this.segId, {required this.extraConnection});

  final DownloadTask task;
  final int segId;

  /// Started by splitting another segment, so a 403 likely means "too many connections".
  final bool extraConnection;

  bool get _stopped => task._stop.isCompleted;

  Future<_Exit> run((HttpResult, int)? initial) async {
    try {
      return await _run(initial);
    } catch (e) {
      // Never let one connection's surprise stall the download.
      return _Failed(_Failure(_FailKind.transient, EngineError.network('$e')));
    }
  }

  Future<_Exit> _run((HttpResult, int)? initial) async {
    var next = initial;
    while (true) {
      final (HttpResult, int) current;
      if (next != null) {
        current = next;
        next = null;
      } else {
        final r = await _request();
        if (r is _Exit) {
          return r;
        }
        current = r as (HttpResult, int);
      }
      final exit = await _read(current.$1, current.$2);
      if (exit != null) {
        return exit;
      }
    }
  }

  /// Asks for the segment's next bytes. Returns `(response, bodyStart)` or an exit.
  Future<Object> _request() async {
    final seg = task._map.byId(segId);
    if (seg == null || _stopped) {
      return const _Stopped();
    }
    final start = seg.claimed;
    final open = seg.end == openEnd;
    final ifRange = task._resumable ? ResponseMeta.ifRangeValue(task._etag, task._lastModified) : null;
    final pending = task._http.get(rangeStart: start, ifRange: ifRange);
    HttpResult? result;
    try {
      result = await Future.any<HttpResult?>([pending, task._stop.future.then((_) => null)]);
    } on EngineError catch (e) {
      return _Failed(_Failure(_FailKind.transient, e));
    }
    if (result == null) {
      pending.then((r) => HttpSession.discard(r.response), onError: (Object _) {});
      return const _Stopped();
    }
    // Size unknown and asked piece by piece: "nothing there" is the end of the file.
    if (open && start > 0 && result.status == 416 && task._http.maxRequest != null) {
      unawaited(HttpSession.discard(result.response));
      return const _Done();
    }
    final check = _checkResponse(result, start);
    if (check is _Failure) {
      unawaited(HttpSession.discard(result.response));
      return _Failed(check);
    }
    return (result, check as int);
  }

  /// Checks a fresh response to `Range: bytes=start-`. Returns the body's file offset or a failure.
  Object _checkResponse(HttpResult result, int start) {
    final meta = ResponseMeta.from(result);
    final f = DownloadTask._statusFailure(meta, extraConnection: extraConnection);
    if (f != null) {
      return f;
    }
    if (meta.status == 206) {
      final first = meta.range?.$1 ?? start;
      final total = meta.range?.$2;
      if (first != start) {
        return _Failure(_FailKind.transient, EngineError.network('the server sent bytes from $first, asked for $start'));
      }
      if (task._size != null && total != null && total != task._size) {
        return const _Failure(_FailKind.changed, EngineError.fileChanged());
      }
      return first;
    }
    // 200: the whole file from byte 0.
    if (start == 0 || task._accept200) {
      return 0;
    }
    if (task._etag != null && meta.etag != null && task._etag != meta.etag) {
      return const _Failure(_FailKind.changed, EngineError.fileChanged());
    }
    return const _Failure(_FailKind.rangeUnsupported, EngineError.rangeNotSupported());
  }

  /// Reads one response into the file. Returns null when the response arrived
  /// whole but the segment isn't finished (ask for the next piece).
  Future<_Exit?> _read(HttpResult result, int bodyStart) async {
    var pos = bodyStart;
    final askedEnd = result.status == 206 ? task._http.rangeEnd(bodyStart) : null;
    final length = result.response.contentLength >= 0 ? result.response.contentLength : null;
    final buffer = BytesBuilder(copy: false);
    var bufferOffset = 0;
    final it = StreamIterator<List<int>>(result.response);

    Future<_Failed?> flush() async {
      if (buffer.isEmpty) {
        return null;
      }
      final data = buffer.takeBytes();
      final offset = bufferOffset;
      try {
        await task._writeAt(offset, data);
      } catch (e) {
        return _Failed(_Failure(_FailKind.fatal, e is EngineError ? e : EngineError.disk('$e')));
      }
      final seg = task._map.byId(segId);
      if (seg != null) {
        seg.written = math.max(seg.written, offset + data.length);
      }
      return null;
    }

    try {
      while (true) {
        if (_stopped) {
          return await flush() ?? const _Stopped();
        }
        Object? next;
        try {
          next = await Future.any<Object?>([
            it.moveNext().timeout(task._engine.config.readTimeout),
            task._stop.future.then((_) => _stopToken),
          ]);
        } on TimeoutException {
          return await flush() ?? const _Failed(_Failure(_FailKind.transient, EngineError.timeout()));
        } catch (e) {
          final error = e is EngineError ? e : EngineError.network(e is IOException ? '$e' : 'connection lost');
          return await flush() ?? _Failed(_Failure(_FailKind.transient, error));
        }
        if (identical(next, _stopToken)) {
          return await flush() ?? const _Stopped();
        }
        if (next != true) {
          // The response ended.
          final failed = await flush();
          if (failed != null) {
            return failed;
          }
          final seg = task._map.byId(segId);
          if (seg == null) {
            return const _Stopped();
          }
          if (seg.end != openEnd && seg.claimed >= seg.end) {
            return const _Done();
          }
          final gotAsked = askedEnd != null && pos == askedEnd + 1;
          final gotSent = length != null && pos == bodyStart + length;
          if (pos > bodyStart && (gotAsked || (gotSent && seg.end != openEnd))) {
            return null;
          }
          return seg.end == openEnd ? const _Done() : const _Failed(_Failure(_FailKind.transient, EngineError.closedEarly()));
        }

        var data = it.current is Uint8List ? it.current as Uint8List : Uint8List.fromList(it.current);
        await task._engine.globalLimiter.take(data.length);
        await task._local.take(data.length);

        while (data.isNotEmpty) {
          final seg = task._map.byId(segId);
          if (seg == null) {
            return const _Stopped();
          }
          if (pos < seg.claimed) {
            // Bytes another request already delivered.
            final skip = math.min(seg.claimed - pos, data.length);
            pos += skip;
            data = Uint8List.sublistView(data, skip);
            continue;
          }
          final available = seg.end == openEnd ? data.length : seg.end - seg.claimed;
          if (available <= 0) {
            if (task._map.tryAbsorbNext(segId)) {
              continue;
            }
            return await flush() ?? const _Done();
          }
          final n = math.min(available, data.length);
          final offset = seg.claimed;
          seg.claimed += n;
          if (buffer.isEmpty) {
            bufferOffset = offset;
          }
          buffer.add(Uint8List.sublistView(data, 0, n));
          data = Uint8List.sublistView(data, n);
          pos += n;
          if (buffer.length >= _flushBytes) {
            final failed = await flush();
            if (failed != null) {
              return failed;
            }
          }
        }
      }
    } finally {
      await it.cancel();
    }
  }
}

const Object _stopToken = Object();
