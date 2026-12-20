"""YouTube's JavaScript challenges, solved with Apple's JavaScriptCore.

yt-dlp normally starts Deno, Node or QuickJS as a separate program to solve
the challenges YouTube puts on its video links (without them, downloads are
slowed to a crawl or refused). iPhone apps can't start other programs, but
JavaScriptCore is part of iOS: this module calls it through ctypes and
registers it with yt-dlp as one more challenge solver.

Importing the module registers the solver. Elsewhere than Apple's systems
(tests on a PC), MDM_JS_TEST=node makes it run Node instead.
"""
from __future__ import annotations

import ctypes
import os
import subprocess
import sys
import tempfile
import threading

from yt_dlp.extractor.youtube.jsc._builtin.ejs import EJSBaseJCP
from yt_dlp.extractor.youtube.jsc.provider import (
    JsChallengeProvider,
    JsChallengeProviderError,
    JsChallengeRequest,
    register_preference,
    register_provider,
)
from yt_dlp.extractor.youtube.pot._provider import BuiltinIEContentProvider

_FRAMEWORK = '/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore'

# console.log collects lines; the challenge script prints its answer with it.
_PRELUDE = '''
var __mdm_out = [];
var console = {
  log: function () { __mdm_out.push(Array.prototype.map.call(arguments, String).join(' ')); },
  error: function () {}, warn: function () {}, info: function () {}, debug: function () {}
};
'''


class _JavaScriptCore:
    def __init__(self):
        lib = ctypes.CDLL(_FRAMEWORK)
        vp = ctypes.c_void_p
        lib.JSGlobalContextCreate.restype = vp
        lib.JSGlobalContextCreate.argtypes = [vp]
        lib.JSGlobalContextRelease.argtypes = [vp]
        lib.JSStringCreateWithUTF8CString.restype = vp
        lib.JSStringCreateWithUTF8CString.argtypes = [ctypes.c_char_p]
        lib.JSStringRelease.argtypes = [vp]
        lib.JSEvaluateScript.restype = vp
        lib.JSEvaluateScript.argtypes = [vp, vp, vp, vp, ctypes.c_int, ctypes.POINTER(vp)]
        lib.JSValueToStringCopy.restype = vp
        lib.JSValueToStringCopy.argtypes = [vp, vp, vp]
        lib.JSStringGetMaximumUTF8CStringSize.restype = ctypes.c_size_t
        lib.JSStringGetMaximumUTF8CStringSize.argtypes = [vp]
        lib.JSStringGetUTF8CString.restype = ctypes.c_size_t
        lib.JSStringGetUTF8CString.argtypes = [vp, ctypes.c_char_p, ctypes.c_size_t]
        self._lib = lib

    def run(self, script: str) -> str:
        """Runs [script] in a fresh context; returns what it printed."""
        ctx = self._lib.JSGlobalContextCreate(None)
        try:
            self._eval(ctx, _PRELUDE)
            self._eval(ctx, script)
            return self._eval(ctx, "__mdm_out.join('\\n')")
        finally:
            self._lib.JSGlobalContextRelease(ctx)

    def _eval(self, ctx, code: str) -> str:
        lib = self._lib
        source = lib.JSStringCreateWithUTF8CString(code.encode('utf-8'))
        error = ctypes.c_void_p()
        try:
            value = lib.JSEvaluateScript(ctx, source, None, None, 1, ctypes.byref(error))
        finally:
            lib.JSStringRelease(source)
        if error.value:
            raise JsChallengeProviderError(f'JavaScriptCore: {self._text(ctx, error.value)}')
        return self._text(ctx, value)

    def _text(self, ctx, value) -> str:
        lib = self._lib
        string = lib.JSValueToStringCopy(ctx, value, None)
        if not string:
            return ''
        try:
            size = lib.JSStringGetMaximumUTF8CStringSize(string)
            buffer = ctypes.create_string_buffer(size)
            lib.JSStringGetUTF8CString(string, buffer, size)
            return buffer.value.decode('utf-8', 'replace')
        finally:
            lib.JSStringRelease(string)


def _node(script: str) -> str:
    """For tests on a PC: the same job done by Node."""
    with tempfile.NamedTemporaryFile('w', suffix='.js', delete=False, encoding='utf-8') as f:
        f.write(_PRELUDE + script + "\nprocess.stdout.write(__mdm_out.join('\\n'));")
    try:
        done = subprocess.run(['node', f.name], capture_output=True, text=True, encoding='utf-8')
        if done.returncode:
            raise JsChallengeProviderError(f'node: {done.stderr.strip()[:1500]}')
        return done.stdout
    finally:
        os.unlink(f.name)


_engine = None
_engine_lock = threading.Lock()


def run_js(script: str) -> str:
    global _engine
    if os.environ.get('MDM_JS_TEST') == 'node':
        return _node(script)
    with _engine_lock:
        if _engine is None:
            _engine = _JavaScriptCore()
    return _engine.run(script)


def available() -> bool:
    if os.environ.get('MDM_JS_TEST') == 'node':
        return True
    # The framework lives in the system's shared cache, not as a file on disk.
    return sys.platform in ('ios', 'darwin')


@register_provider
class JavaScriptCoreJCP(EJSBaseJCP, BuiltinIEContentProvider):
    PROVIDER_NAME = 'javascriptcore'
    JS_RUNTIME_NAME = 'javascriptcore'

    def is_available(self, /) -> bool:
        return available() and self._available

    def _run_js_runtime(self, stdin: str, /) -> str:
        return run_js(stdin)


@register_preference(JavaScriptCoreJCP)
def _preference(provider: JsChallengeProvider, requests: list[JsChallengeRequest]) -> int:
    return 1000
