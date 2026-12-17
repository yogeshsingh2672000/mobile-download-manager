/// What kind of problem ended (or interrupted) a download.
enum EngineErrorKind {
  invalidUrl,
  network,
  timeout,
  http,
  authRequired,
  notFound,
  linkExpired,
  fileChanged,
  rangeNotSupported,
  closedEarly,
  diskFull,
  disk,
  tooManyRetries,
  media,
}

/// A download problem, with a message fit to show the user.
class EngineError implements Exception {
  const EngineError(this.kind, this.message, {this.status});

  factory EngineError.http(int status) {
    return switch (status) {
      401 => EngineError(EngineErrorKind.authRequired, 'The server wants a login (HTTP 401).', status: status),
      403 || 410 => EngineError(EngineErrorKind.linkExpired, 'The link has expired or access was refused (HTTP $status).', status: status),
      404 => EngineError(EngineErrorKind.notFound, 'The file was not found on the server (HTTP 404).', status: status),
      416 => EngineError(EngineErrorKind.fileChanged, 'The file changed on the server.', status: status),
      _ => EngineError(EngineErrorKind.http, 'The server answered HTTP $status.', status: status),
    };
  }

  const EngineError.network(String detail) : this(EngineErrorKind.network, 'Network error: $detail');
  const EngineError.timeout() : this(EngineErrorKind.timeout, 'The server stopped sending data.');
  const EngineError.closedEarly() : this(EngineErrorKind.closedEarly, 'The server closed the connection early.');
  const EngineError.fileChanged() : this(EngineErrorKind.fileChanged, 'The file changed on the server.');
  const EngineError.rangeNotSupported()
      : this(EngineErrorKind.rangeNotSupported, 'The server does not support resuming.');
  const EngineError.disk(String detail) : this(EngineErrorKind.disk, 'Storage error: $detail');

  final EngineErrorKind kind;
  final String message;
  final int? status;

  @override
  String toString() => message;
}
