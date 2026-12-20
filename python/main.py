"""yt-dlp inside MDM on iPhone.

iPhone apps can't start other programs, so MDM runs yt-dlp inside itself (with
Python embedded by serious_python). This module is a small web server on
127.0.0.1 that MDM's Flutter side asks to look up links (/extract) and to
download streams yt-dlp fetches itself (/download). Every request must carry
the token MDM chose (X-MDM-Token), so no other app on the phone can use it.

Environment (set by MDM): MDM_DATA, a writable folder; MDM_TOKEN.
The server writes its port to MDM_DATA/port once it is listening.
"""
from __future__ import annotations

import io
import json
import os
import shutil
import socket
import sys
import threading
import time
import traceback
import urllib.request
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DATA = os.environ.get('MDM_DATA') or os.path.abspath('mdm-data')
TOKEN = os.environ.get('MDM_TOKEN', '')
UPDATES = os.path.join(DATA, 'ytdlp')  # newer yt-dlp downloaded by /update
CACHE = os.path.join(DATA, 'cache')
LOG = os.path.join(DATA, 'python.log')
os.makedirs(CACHE, exist_ok=True)

# The challenge solver parses YouTube's 2-3 MB player script; give it room.
threading.stack_size(16 * 1024 * 1024)

_log_lock = threading.Lock()


def log(message: str) -> None:
    line = f'{time.strftime("%H:%M:%S")} {message}\n'
    with _log_lock:
        try:
            if os.path.exists(LOG) and os.path.getsize(LOG) > 512 * 1024:
                os.replace(LOG, LOG + '.old')
            with open(LOG, 'a', encoding='utf-8') as f:
                f.write(line)
        except OSError:
            pass


# ───────────────────────────── yt-dlp, updatable ─────────────────────────────

class _Gate:
    """Lookups and downloads share yt-dlp; an update waits until none run."""

    def __init__(self):
        self._cond = threading.Condition()
        self._readers = 0
        self._writing = False

    def __enter__(self):
        with self._cond:
            while self._writing:
                self._cond.wait()
            self._readers += 1

    def __exit__(self, *_):
        with self._cond:
            self._readers -= 1
            self._cond.notify_all()

    def exclusive(self):
        gate = self

        class _Exclusive:
            def __enter__(self):
                with gate._cond:
                    while gate._writing or gate._readers:
                        gate._cond.wait()
                    gate._writing = True

            def __exit__(self, *_):
                with gate._cond:
                    gate._writing = False
                    gate._cond.notify_all()

        return _Exclusive()


gate = _Gate()
_ready = threading.Event()
_import_error: str | None = None
ytdlp = None


def _load_ytdlp() -> None:
    """Imports yt-dlp, preferring an updated copy over the bundled one."""
    global ytdlp
    for name in list(sys.modules):
        if name == 'yt_dlp' or name.startswith(('yt_dlp.', 'yt_dlp_ejs', 'mdm_jsc')):
            del sys.modules[name]
    if UPDATES in sys.path:
        sys.path.remove(UPDATES)
    if os.path.isdir(os.path.join(UPDATES, 'yt_dlp')):
        sys.path.insert(0, UPDATES)
    import yt_dlp
    import mdm_jsc  # noqa: F401  (registers the JavaScriptCore solver)
    ytdlp = yt_dlp
    log(f'yt-dlp {yt_dlp.version.__version__} ready')


def _startup() -> None:
    global _import_error
    try:
        _load_ytdlp()
    except Exception:
        _import_error = traceback.format_exc()
        log(f'yt-dlp failed to load: {_import_error}')
    _ready.set()


def _need_ytdlp():
    _ready.wait()
    if ytdlp is None:
        raise RuntimeError(f'yt-dlp could not start: {_import_error}')
    return ytdlp


class _Logger:
    """yt-dlp's messages: warnings and errors go to MDM's log file."""

    def __init__(self):
        self.lines: list[str] = []

    def debug(self, msg):
        if msg.startswith('[debug] '):
            return
        self.lines.append(msg)

    def info(self, msg):
        self.lines.append(msg)

    def warning(self, msg):
        self.lines.append(f'WARNING: {msg}')
        log(f'yt-dlp: WARNING: {msg}')

    def error(self, msg):
        self.lines.append(msg)
        log(f'yt-dlp: {msg}')


def _options(req: dict, logger: _Logger) -> dict:
    headers = dict(req.get('headers') or {})
    opts = {
        'quiet': True,
        'noprogress': True,
        'logger': logger,
        'cachedir': CACHE,
        'noplaylist': True,
        # The solver script ships with the app (yt-dlp-ejs); after a yt-dlp
        # update it may need a newer one from yt-dlp's GitHub releases.
        'remote_components': ['ejs:github'],
        'retries': 10,
        'socket_timeout': 30,
    }
    if headers:
        opts['http_headers'] = headers
    if req.get('cookies'):
        opts['cookiefile'] = req['cookies']
    return opts


def extract(req: dict) -> str:
    yt = _need_ytdlp()
    logger = _Logger()
    started = time.time()
    with gate:
        with yt.YoutubeDL(_options(req, logger)) as ydl:
            info = ydl.extract_info(req['url'], download=False)
            info = ydl.sanitize_info(info)
    log(f'looked up {req["url"]} in {time.time() - started:.1f} s')
    return json.dumps(info)


def solve(req: dict) -> dict:
    """Self-check of MDM's YouTube puzzle solver (JavaScriptCore): solves the
    given n and signature puzzles of one YouTube player file."""
    yt = _need_ytdlp()
    from yt_dlp.extractor.youtube.jsc.provider import (
        JsChallengeRequest, JsChallengeType, NChallengeInput, SigChallengeInput)
    started = time.time()
    with gate:
        with yt.YoutubeDL(_options({}, _Logger())) as ydl:
            ie = ydl.get_info_extractor('Youtube')
            ie.initialize()
            solver = next(p for p in ie._jsc_director.providers.values() if p.PROVIDER_NAME == 'javascriptcore')
            player = req['player_url']
            requests = [
                JsChallengeRequest(JsChallengeType.N, NChallengeInput(player, req.get('n', []))),
                JsChallengeRequest(JsChallengeType.SIG, SigChallengeInput(player, req.get('sig', []))),
            ]
            out = {'runtime': solver.PROVIDER_NAME}
            for r in solver.bulk_solve(requests):
                if r.error:
                    raise r.error
                out[r.request.type.value] = r.response.output.results
    out['seconds'] = round(time.time() - started, 1)
    return out


class _Cancelled(Exception):
    pass


_cancelled: set[str] = set()


def download(req: dict, send) -> None:
    """Downloads one format; [send] gets progress dicts."""
    yt = _need_ytdlp()
    job = req['id']
    _cancelled.discard(job)
    logger = _Logger()

    def hook(d):
        if job in _cancelled:
            raise _Cancelled()
        if d.get('status') != 'downloading':
            return
        done = d.get('downloaded_bytes') or 0
        total = d.get('total_bytes') or d.get('total_bytes_estimate') or 0
        speed = d.get('speed') or 0
        eta = d.get('eta') or 0
        percent = done * 100 / total if total else 0
        mib = 1024 * 1024
        line = (f'[download] {percent:5.1f}% of ~{total / mib:.2f}MiB at {speed / mib:.2f}MiB/s '
                f'ETA {int(eta) // 60:02d}:{int(eta) % 60:02d}')
        send({'percent': percent, 'eta': int(eta), 'line': line})

    opts = _options(req, logger)
    opts.update({
        'format': req['format'],
        'outtmpl': {'default': req['output']},
        'continuedl': True,
        'concurrent_fragment_downloads': 8,
        'fragment_retries': 15,
        'skip_unavailable_fragments': False,
        'retry_sleep_functions': {
            'fragment': lambda n: min(30, 2 ** n),
            'http': lambda n: min(30, 2 ** n),
        },
        'progress_hooks': [hook],
        'fixup': 'never',  # no FFmpeg on iPhone; MDM finishes the file itself
    })
    with gate:
        with yt.YoutubeDL(opts) as ydl:
            code = ydl.download([req['url']])
    if code:
        raise RuntimeError('\n'.join(l for l in logger.lines if l.startswith('ERROR')) or 'yt-dlp failed')


def update() -> str:
    """Fetches the newest yt-dlp (and its solver scripts) from PyPI.
    Returns DONE or ALREADY_UP_TO_DATE, like youtubedl-android."""
    yt = _need_ytdlp()
    current = yt.version.__version__
    with urllib.request.urlopen('https://pypi.org/pypi/yt-dlp/json', timeout=30) as r:
        meta = json.load(r)
    latest = meta['info']['version']
    if _version(latest) <= _version(current):
        return 'ALREADY_UP_TO_DATE'
    staging = UPDATES + '.new'
    shutil.rmtree(staging, ignore_errors=True)
    os.makedirs(staging)
    for package in ('yt-dlp', 'yt-dlp-ejs'):
        with urllib.request.urlopen(f'https://pypi.org/pypi/{package}/json', timeout=30) as r:
            info = json.load(r)
        wheel = next(u for u in info['urls'] if u['packagetype'] == 'bdist_wheel')
        with urllib.request.urlopen(wheel['url'], timeout=120) as r:
            zipfile.ZipFile(io.BytesIO(r.read())).extractall(staging)
    with gate.exclusive():
        shutil.rmtree(UPDATES, ignore_errors=True)
        os.replace(staging, UPDATES)
        _load_ytdlp()
    log(f'updated yt-dlp {current} -> {latest}')
    return 'DONE'


def _version(v: str) -> tuple:
    return tuple(int(p) for p in v.split('.') if p.isdigit())


# ───────────────────────────── the server ─────────────────────────────

class Handler(BaseHTTPRequestHandler):
    server_version = 'MDM'

    def log_message(self, *args):
        pass

    def _reply(self, code: int, body: dict | str) -> None:
        data = (body if isinstance(body, str) else json.dumps(body)).encode('utf-8')
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.headers.get('X-MDM-Token') != TOKEN:
            return self._reply(403, {'error': 'forbidden'})
        if self.path == '/ping':
            ready = _ready.is_set()
            version = ytdlp.version.__version__ if ytdlp else None
            return self._reply(200, {'ready': ready, 'ytdlp': version, 'error': _import_error})
        if self.path == '/log':
            try:
                with open(LOG, encoding='utf-8') as f:
                    return self._reply(200, {'log': f.read()[-20000:]})
            except OSError:
                return self._reply(200, {'log': ''})
        return self._reply(404, {'error': 'not found'})

    def do_POST(self):
        if self.headers.get('X-MDM-Token') != TOKEN:
            return self._reply(403, {'error': 'forbidden'})
        length = int(self.headers.get('Content-Length') or 0)
        req = json.loads(self.rfile.read(length) or b'{}')
        try:
            if self.path == '/extract':
                return self._reply(200, extract(req))
            if self.path == '/update':
                return self._reply(200, {'status': update()})
            if self.path == '/solve':
                return self._reply(200, solve(req))
            if self.path == '/cancel':
                _cancelled.add(req['id'])
                return self._reply(200, {'ok': True})
            if self.path == '/download':
                return self._stream_download(req)
            return self._reply(404, {'error': 'not found'})
        except Exception as e:  # yt-dlp's DownloadError carries "ERROR: ..."
            log(f'{self.path} failed: {traceback.format_exc()}')
            return self._reply(500, {'error': str(e)})

    def _stream_download(self, req: dict) -> None:
        """Answers with one JSON line per progress update, then a last line
        with "done" or "error". The connection closes at the end."""
        self.send_response(200)
        self.send_header('Content-Type', 'application/x-ndjson')
        self.end_headers()
        lock = threading.Lock()

        def send(obj):
            with lock:
                self.wfile.write((json.dumps(obj) + '\n').encode('utf-8'))
                self.wfile.flush()

        try:
            download(req, send)
            send({'done': True})
        except _Cancelled:
            send({'error': 'cancelled', 'cancelled': True})
        except Exception as e:
            log(f'download failed: {traceback.format_exc()}')
            send({'error': str(e)})


def _serve_once() -> None:
    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    server.daemon_threads = True
    port = server.server_address[1]
    port_file = os.path.join(DATA, 'port')
    with open(port_file + '.tmp', 'w') as f:
        f.write(str(port))
    os.replace(port_file + '.tmp', port_file)
    log(f'listening on port {port}')

    # iOS may take a listening socket away while the app is suspended. Check
    # it every second and start a fresh server (on a new port) when it's gone.
    def watch():
        while True:
            time.sleep(1)
            try:
                socket.create_connection(('127.0.0.1', port), timeout=2).close()
            except OSError:
                log('the server socket stopped answering; restarting it')
                server.shutdown()
                return

    threading.Thread(target=watch, daemon=True).start()
    try:
        server.serve_forever()
    finally:
        server.server_close()


def main() -> None:
    log(f'starting (Python {sys.version.split()[0]}, {sys.platform})')
    threading.Thread(target=_startup, daemon=True).start()
    while True:
        try:
            _serve_once()
        except Exception:
            log(f'server failed: {traceback.format_exc()}')
        time.sleep(0.5)


# serious_python runs this file as the program itself.
main()
