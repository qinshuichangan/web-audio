// 注入到每个网页（包括 iframe）里的脚本：找出页面用到的音频地址，发给 App。
let snifferJS = #"""
(function () {
  if (window.__waInstalled) return;
  window.__waInstalled = true;
  window.__waBlobs = window.__waBlobs || {};

  var EXT = /\.(mp3|m4a|m4b|aac|wav|ogg|oga|opus|flac|amr|wma|webm|mp4|m3u8)(\?|#|$)/i;
  var MEDIA_CT = /^(audio\/|video\/)|mpegurl/i;
  var seen = {};

  function abs(u) {
    try { return new URL(u, location.href).href; } catch (e) { return null; }
  }

  function report(u, how, mime) {
    if (u == null) return;
    u = String(u).trim();
    if (!u || u.indexOf('data:') === 0 || u.indexOf('about:') === 0) return;
    var a = u.indexOf('blob:') === 0 ? u : abs(u);
    if (!a || seen[a]) return;
    seen[a] = 1;
    try {
      window.webkit.messageHandlers.wa.postMessage({
        url: a, how: how || '', mime: mime || '', page: location.href
      });
    } catch (e) {}
  }

  function maybe(u, how) {
    if (u != null && EXT.test(String(u))) report(u, how);
  }

  // 1. 播放器开始加载 / 播放时，直接拿真正在播的地址
  ['loadstart', 'loadedmetadata', 'play', 'playing'].forEach(function (ev) {
    document.addEventListener(ev, function (e) {
      var t = e.target;
      if (t && (t.tagName === 'AUDIO' || t.tagName === 'VIDEO')) {
        report(t.currentSrc || t.src, t.tagName.toLowerCase());
      }
    }, true);
  });

  // 2. 脚本给 <audio>/<video>/<source> 设置 src
  function hookSrc(proto, tag) {
    try {
      var d = Object.getOwnPropertyDescriptor(proto, 'src');
      if (!d || !d.set) return;
      Object.defineProperty(proto, 'src', {
        configurable: true, enumerable: d.enumerable, get: d.get,
        set: function (v) {
          try { report(v, (this.tagName || tag).toLowerCase()); } catch (e) {}
          return d.set.call(this, v);
        }
      });
    } catch (e) {}
  }
  if (window.HTMLMediaElement) hookSrc(HTMLMediaElement.prototype, 'audio');
  if (window.HTMLSourceElement) hookSrc(HTMLSourceElement.prototype, 'source');

  try {
    var oSetAttr = Element.prototype.setAttribute;
    Element.prototype.setAttribute = function (n, v) {
      try {
        if (String(n).toLowerCase() === 'src' && /^(AUDIO|VIDEO|SOURCE)$/.test(this.tagName)) {
          report(v, this.tagName.toLowerCase());
        }
      } catch (e) {}
      return oSetAttr.apply(this, arguments);
    };
  } catch (e) {}

  // 3. new Audio(地址)
  try {
    var OA = window.Audio;
    if (OA) {
      var NA = function (u) {
        var a = arguments.length ? new OA(u) : new OA();
        if (u) report(u, 'audio');
        return a;
      };
      NA.prototype = OA.prototype;
      window.Audio = NA;
    }
  } catch (e) {}

  // 4. fetch / XMLHttpRequest 请求的音频（地址带音频后缀，或者返回的类型是音频）
  try {
    if (window.fetch) {
      var oFetch = window.fetch;
      window.fetch = function (input) {
        var u = null;
        try { u = typeof input === 'string' ? input : (input && input.url) || String(input); } catch (e) {}
        maybe(u, 'fetch');
        var p = oFetch.apply(this, arguments);
        try {
          p.then(function (res) {
            try {
              var ct = res.headers.get('content-type') || '';
              if (MEDIA_CT.test(ct)) report(res.url || u, 'fetch', ct);
            } catch (e) {}
          }, function () {});
        } catch (e) {}
        return p;
      };
    }
  } catch (e) {}

  try {
    var oOpen = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function (m, u) {
      try { this.__waUrl = String(u); maybe(this.__waUrl, 'xhr'); } catch (e) {}
      return oOpen.apply(this, arguments);
    };
    var oSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.send = function () {
      var x = this;
      try {
        x.addEventListener('load', function () {
          try {
            var ct = x.getResponseHeader('content-type') || '';
            if (MEDIA_CT.test(ct)) report(x.responseURL || x.__waUrl, 'xhr', ct);
          } catch (e) {}
        });
      } catch (e) {}
      return oSend.apply(this, arguments);
    };
  } catch (e) {}

  // 5. blob: 地址（页面先把音频下载成 Blob 再播放）
  try {
    var oCreate = URL.createObjectURL;
    URL.createObjectURL = function (obj) {
      var u = oCreate.apply(this, arguments);
      try {
        if (typeof Blob !== 'undefined' && obj instanceof Blob) {
          var t = (obj.type || '').toLowerCase();
          var media = /^(audio|video)\//.test(t);
          var untyped = (t === '' || t === 'application/octet-stream') && obj.size > 50000;
          if (media || untyped) {
            window.__waBlobs[u] = obj;
            if (media) report(u, 'blob', t);
          }
        }
      } catch (e) {}
      return u;
    };
  } catch (e) {}

  // 7. 点过（并且打开了）的链接做标记：变灰 + ✓
  var isTop = (window.top === window);
  var marks = {};
  function norm(t) { return String(t || '').replace(/\s+/g, ' ').trim().slice(0, 100); }
  function boxOf(el) {
    if (!el || el.nodeType !== 1) return null;
    var c = el.closest('a,button,[role="button"],[onclick]') || el;
    var t = norm(c.innerText);
    if (!t) return null;
    while (c.parentElement && c.parentElement !== document.body &&
           norm(c.parentElement.innerText) === t) c = c.parentElement;
    return c;
  }
  function keyOf(box) { return location.pathname + '|' + norm(box.innerText); }
  function ensureCss() {
    if (document.getElementById('__wa_mark_css') || !document.head) return;
    var st = document.createElement('style');
    st.id = '__wa_mark_css';
    st.textContent = '.__wa_visited{background-color:#e2e2e2 !important;opacity:.7;}' +
      '.__wa_visited::after{content:" \u2713";color:#2e7d32;font-weight:bold;}';
    document.head.appendChild(st);
  }
  function applyMarks() {
    if (!isTop || !document.body) return;
    var prefix = location.pathname + '|', has = false;
    for (var k in marks) { if (k.indexOf(prefix) === 0) { has = true; break; } }
    if (!has) return;
    ensureCss();
    var w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null), n;
    while ((n = w.nextNode())) {
      if (!n.nodeValue || !n.nodeValue.trim()) continue;
      var b = boxOf(n.parentElement);
      if (b && marks[keyOf(b)] && !b.classList.contains('__wa_visited')) b.classList.add('__wa_visited');
    }
  }
  window.__waSetMarks = function (list) {
    marks = {};
    (list || []).forEach(function (k) { marks[k] = 1; });
    applyMarks();
  };
  if (window.__waMarks) window.__waSetMarks(window.__waMarks);

  var lastClick = null;
  if (isTop) {
    document.addEventListener('click', function (e) {
      try {
        var b = boxOf(e.target);
        if (!b) return;
        lastClick = { box: b, time: Date.now() };
        window.webkit.messageHandlers.wa.postMessage({ type: 'click', key: keyOf(b), page: location.href });
      } catch (err) {}
    }, true);
    // 点了之后页面跳走：先标上，按「返回」回来时就是标好的
    window.addEventListener('pagehide', function () {
      if (lastClick && Date.now() - lastClick.time < 5000) {
        ensureCss();
        lastClick.box.classList.add('__wa_visited');
      }
    });
    window.addEventListener('pageshow', applyMarks);
  }

  // 6. 页面上已经有的播放器、音频链接、已加载的资源
  function scan() {
    try {
      var els = document.querySelectorAll('audio,video,source');
      for (var i = 0; i < els.length; i++) {
        var el = els[i];
        report(el.currentSrc || el.src || el.getAttribute('src'), el.tagName.toLowerCase());
      }
      var links = document.querySelectorAll('a[href]');
      for (var j = 0; j < links.length; j++) maybe(links[j].href, 'link');
      var res = performance.getEntriesByType('resource');
      for (var k = 0; k < res.length; k++) maybe(res[k].name, 'resource');
    } catch (e) {}
    try { applyMarks(); } catch (e) {}
  }

  var timer = null;
  function scanSoon() {
    if (timer) return;
    timer = setTimeout(function () { timer = null; scan(); }, 500);
  }

  document.addEventListener('DOMContentLoaded', function () {
    scan();
    try {
      new MutationObserver(scanSoon).observe(document.documentElement, {
        childList: true, subtree: true, attributes: true, attributeFilter: ['src', 'href']
      });
    } catch (e) {}
  });
  window.addEventListener('load', scan);
  try {
    new PerformanceObserver(function (list) {
      list.getEntries().forEach(function (en) { maybe(en.name, 'resource'); });
    }).observe({ type: 'resource', buffered: true });
  } catch (e) {}
})();
"""#

// App 在网页里读取文件（用页面自己的登录状态），每次读一段，返回 base64。
let readChunkJS = #"""
window.__waBlobs = window.__waBlobs || {};
let b = window.__waBlobs[u];
if (!b) {
  const r = await fetch(u, { credentials: 'include' });
  if (!r.ok) throw new Error('HTTP ' + r.status);
  b = await r.blob();
  window.__waBlobs[u] = b;
}
const part = new Uint8Array(await b.slice(s, s + n).arrayBuffer());
let str = '';
for (let i = 0; i < part.length; i += 0x8000) {
  str += String.fromCharCode.apply(null, part.subarray(i, i + 0x8000));
}
const size = b.size, type = b.type || '';
if (s + n >= size && !u.startsWith('blob:')) delete window.__waBlobs[u];
return { size: size, type: type, data: btoa(str) };
"""#
