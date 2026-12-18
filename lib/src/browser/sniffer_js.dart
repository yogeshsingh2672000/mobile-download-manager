/// Runs in every page (and frame) of MDM's browser before the page's own
/// scripts, like the CDM extension's sniffer: it reports videos the page loads
/// to MDM through the `mdmMedia` handler.
///
/// It watches the page's fetch() and XMLHttpRequest answers (HLS/DASH
/// playlists, also when disguised as .txt or .json), <video>/<audio> elements,
/// and the browser's list of loaded resources. Stream pieces (.ts, .m4s) are
/// ignored: only whole files and playlists are reported.
///
/// It also hands window.open() pop-ups to MDM (`mdmPopup`), which loads
/// same-site ones in place and drops the rest (ads): Android doesn't tell MDM
/// where a pop-up opened by a script was going.
const String snifferJs = r'''
(function () {
  if (window.__mdmSniffer) return;
  window.__mdmSniffer = true;
  var seen = {};
  var MEDIA = /\.(m3u8|mpd|mp4|m4v|webm|mov|mkv|flv|3gp|mp3|m4a|aac|ogg|opus|wav|flac)(\?|#|$)/i;
  var PIECE = /\.(ts|m4s|m4f|cmfv|cmfa|key)(\?|#|$)|[\/_-](seg|segment|frag|fragment|chunk)[-_]?\d/i;

  function report(url, type) {
    try {
      if (!url) return;
      url = new URL(String(url), location.href).href;
      if (!/^https?:/i.test(url) || seen[url]) return;
      seen[url] = true;
      window.flutter_inappwebview.callHandler('mdmMedia', {
        url: url, type: type || '', page: location.href, title: document.title || ''
      });
    } catch (e) {}
  }

  function consider(url, type) {
    if (!url || /^(blob|data):/i.test(String(url))) return;
    type = String(type || '').toLowerCase();
    if (/mpegurl|dash\+xml/.test(type)) return report(url, type);
    if (PIECE.test(String(url))) return;
    if (/^(video|audio)\//.test(type) || MEDIA.test(String(url))) report(url, type);
  }

  function looksLikePlaylist(text) {
    if (typeof text !== 'string') return null;
    var head = text.slice(0, 4096);
    if (/^\uFEFF?\s*#EXTM3U/.test(head)) return 'application/vnd.apple.mpegurl';
    if (/<MPD[\s>]/.test(head)) return 'application/dash+xml';
    return null;
  }

  // fetch()
  var nativeFetch = window.fetch;
  if (typeof nativeFetch === 'function') {
    window.fetch = function () {
      var promise = nativeFetch.apply(this, arguments);
      try {
        promise.then(function (response) {
          try {
            var type = response.headers.get('content-type') || '';
            consider(response.url, type);
            if (/text|json|octet-stream|mpegurl|xml/i.test(type) || !type) {
              response.clone().text().then(function (t) {
                var kind = looksLikePlaylist(t);
                if (kind) report(response.url, kind);
              }, function () {});
            }
          } catch (e) {}
        }, function () {});
      } catch (e) {}
      return promise;
    };
  }

  // XMLHttpRequest (most players use it)
  var proto = XMLHttpRequest.prototype;
  var open = proto.open;
  var send = proto.send;
  proto.open = function (method, url) {
    this.__mdmUrl = url;
    return open.apply(this, arguments);
  };
  proto.send = function () {
    var xhr = this;
    try {
      xhr.addEventListener('readystatechange', function () {
        if (xhr.readyState === 2) {
          try { consider(xhr.responseURL || xhr.__mdmUrl, xhr.getResponseHeader('content-type')); } catch (e) {}
        }
      });
      xhr.addEventListener('load', function () {
        try {
          if (xhr.responseType === '' || xhr.responseType === 'text') {
            var kind = looksLikePlaylist(xhr.responseText);
            if (kind) report(xhr.responseURL || xhr.__mdmUrl, kind);
          }
        } catch (e) {}
      });
    } catch (e) {}
    return send.apply(this, arguments);
  };

  // <video> and <audio> elements with a real address
  function scan() {
    try {
      var elements = document.querySelectorAll('video, audio, video source, audio source');
      for (var i = 0; i < elements.length; i++) {
        var el = elements[i];
        var src = el.currentSrc || el.src;
        var tag = (el.closest && el.closest('audio')) ? 'audio/' : 'video/';
        if (src) consider(src, el.type || tag);
      }
    } catch (e) {}
  }
  document.addEventListener('play', scan, true);
  document.addEventListener('loadedmetadata', scan, true);
  setInterval(scan, 3000);

  // Pop-ups
  window.open = function (url) {
    try {
      if (url) {
        window.flutter_inappwebview.callHandler('mdmPopup', {
          url: new URL(String(url), location.href).href,
          tapped: navigator.userActivation ? navigator.userActivation.isActive : true
        });
      }
    } catch (e) {}
    return null;
  };

  // Everything the page loaded, including what <video> fetched itself.
  try {
    new PerformanceObserver(function (list) {
      list.getEntries().forEach(function (entry) { consider(entry.name, ''); });
    }).observe({ type: 'resource', buffered: true });
  } catch (e) {}
})();
''';
