/// LX 音源 JS 垫片（prelude）：在用户音源脚本求值前注入，构造
/// `globalThis.lx` 宿主对象。
///
/// 协议（样本包 405 个 js 核实，含官方自定义源模板）：
/// - 源顶层 `const {EVENT_NAMES, request, on, send, env, version,
///   currentScriptInfo, utils} = globalThis.lx`
/// - `on(EVENT_NAMES.request, handler)` 注册请求处理器，
///   handler({source, action, info}) 返回 Promise
/// - `send(EVENT_NAMES.inited, {sources:{kw:{name,type:'music',
///   actions:[...], qualitys:[...]}}})` 宣告能力（可异步，
///   如先拉 init.conf 再 send）；`send(EVENT_NAMES.updateAlert, {...})`
///   升级提示（本宿主只记录不弹窗）
/// - `request(url, options, callback(err, resp, body))`，
///   resp={statusCode, headers, body}，body 为 JSON 时已解析成对象
/// - `utils.buffer.from/bufToString`、`utils.crypto.md5/aesEncrypt`
///   （星海/Z聚合等源在用；md5/aes 借 catlib crypto-js，
///   由 lx_host 在源含 utils 时预置 CryptoJS 全局）
///
/// 引擎事实（qjs eval worker）：同步 `_http(url, options)` 宿主函数
/// + 微任务排空，无 setTimeout/fetch/URL。request 因此同步执行
/// _http 后同步回调——源侧 Promise 链全是微任务，evaluate 返回前
/// 被 _drainJobs 排空，结果经 console.log 标记行带出（lx_host）。
/// setTimeout 垫片忽略延时按微任务触发（带次数上限防自旋）：
/// 靠定时器做真实等待/轮询节流的源在此模型下不可用。
const String lxPreludeJs = r'''
(function () {
  var __lx = { handler: null, inited: null, updateAlert: null };
  globalThis.__lx = __lx;

  // ---------- 字节/编码工具 ----------
  function utf8Encode(str) {
    var out = [];
    var s = unescape(encodeURIComponent(String(str)));
    for (var i = 0; i < s.length; i++) out.push(s.charCodeAt(i) & 0xff);
    return new Uint8Array(out);
  }
  function utf8Decode(bytes) {
    var s = '';
    for (var i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
    try { return decodeURIComponent(escape(s)); } catch (e) { return s; }
  }
  function hexEncode(bytes) {
    var s = '';
    for (var i = 0; i < bytes.length; i++) {
      s += ('0' + bytes[i].toString(16)).slice(-2);
    }
    return s;
  }
  function hexDecode(str) {
    var clean = String(str).replace(/[^0-9a-fA-F]/g, '');
    var out = new Uint8Array(clean.length >> 1);
    for (var i = 0; i < out.length; i++) {
      out[i] = parseInt(clean.substr(i * 2, 2), 16);
    }
    return out;
  }
  var B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  function b64Encode(bytes) {
    var s = '';
    for (var i = 0; i < bytes.length; i += 3) {
      var a = bytes[i], b = bytes[i + 1], c = bytes[i + 2];
      s += B64[a >> 2];
      s += B64[((a & 3) << 4) | ((b || 0) >> 4)];
      s += b === undefined ? '=' : B64[((b & 15) << 2) | ((c || 0) >> 6)];
      s += c === undefined ? '=' : B64[c & 63];
    }
    return s;
  }
  function b64Decode(str) {
    var clean = String(str).replace(/[^A-Za-z0-9+/=]/g, '');
    var out = [];
    for (var i = 0; i < clean.length; i += 4) {
      var a = B64.indexOf(clean[i]), b = B64.indexOf(clean[i + 1]);
      var c = B64.indexOf(clean[i + 2]), d = B64.indexOf(clean[i + 3]);
      out.push(((a << 2) | (b >> 4)) & 0xff);
      if (clean[i + 2] !== '=' && c >= 0) out.push((((b & 15) << 4) | (c >> 2)) & 0xff);
      if (clean[i + 3] !== '=' && d >= 0) out.push((((c & 3) << 6) | d) & 0xff);
    }
    return new Uint8Array(out);
  }
  function toBytes(data, encoding) {
    if (data == null) return new Uint8Array(0);
    if (data instanceof Uint8Array) return data;
    if (Array.isArray(data)) return new Uint8Array(data);
    if (data instanceof ArrayBuffer) return new Uint8Array(data);
    var enc = String(encoding || 'utf-8').toLowerCase();
    if (enc === 'hex') return hexDecode(data);
    if (enc === 'base64') return b64Decode(data);
    if (enc === 'binary' || enc === 'latin1') {
      var s = String(data), out = new Uint8Array(s.length);
      for (var i = 0; i < s.length; i++) out[i] = s.charCodeAt(i) & 0xff;
      return out;
    }
    return utf8Encode(data);
  }
  function bufToString(buf, encoding) {
    var bytes = toBytes(buf);
    var enc = String(encoding || 'utf-8').toLowerCase();
    if (enc === 'hex') return hexEncode(bytes);
    if (enc === 'base64') return b64Encode(bytes);
    if (enc === 'binary' || enc === 'latin1') {
      var s = '';
      for (var i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
      return s;
    }
    return utf8Decode(bytes);
  }
  function makeBuffer(data, encoding) {
    var bytes = toBytes(data, encoding);
    // 挂 toString(enc)：部分源直接 buf.toString('hex')
    try {
      Object.defineProperty(bytes, 'toString', {
        value: function (enc) { return bufToString(bytes, enc); },
        writable: true, configurable: true,
      });
    } catch (e) {}
    return bytes;
  }

  // ---------- utils.crypto（借 catlib CryptoJS） ----------
  function needCryptoJs(name) {
    if (typeof CryptoJS === 'undefined') {
      throw new Error('utils.crypto.' + name + ' 需要 CryptoJS，宿主未预置');
    }
    return CryptoJS;
  }
  function bytesToWordArray(C, bytes) {
    var words = [];
    for (var i = 0; i < bytes.length; i++) {
      words[i >> 2] = (words[i >> 2] || 0) | (bytes[i] << (24 - (i % 4) * 8));
    }
    return C.lib.WordArray.create(words, bytes.length);
  }
  function wordArrayToBytes(wa) {
    var out = new Uint8Array(wa.sigBytes);
    for (var i = 0; i < wa.sigBytes; i++) {
      out[i] = (wa.words[i >> 2] >>> (24 - (i % 4) * 8)) & 0xff;
    }
    return out;
  }
  function aesCrypt(data, mode, key, iv, encrypt) {
    var C = needCryptoJs(encrypt ? 'aesEncrypt' : 'aesDecrypt');
    var m = String(mode || 'aes-128-ecb').toLowerCase();
    var cfg = { mode: m.indexOf('cbc') >= 0 ? C.mode.CBC : C.mode.ECB,
                padding: C.pad.Pkcs7 };
    if (cfg.mode === C.mode.CBC) cfg.iv = bytesToWordArray(C, toBytes(iv));
    var keyWa = bytesToWordArray(C, toBytes(key));
    var dataWa = bytesToWordArray(C, toBytes(data));
    var out = encrypt
      ? C.AES.encrypt(dataWa, keyWa, cfg).ciphertext
      : C.AES.decrypt({ ciphertext: dataWa }, keyWa, cfg);
    return makeBuffer(wordArrayToBytes(out));
  }
  var utils = {
    buffer: {
      from: function (data, encoding) { return makeBuffer(data, encoding); },
      bufToString: bufToString,
    },
    crypto: {
      md5: function (str) {
        return needCryptoJs('md5').MD5(String(str)).toString();
      },
      aesEncrypt: function (data, mode, key, iv) {
        return aesCrypt(data, mode, key, iv, true);
      },
      aesDecrypt: function (data, mode, key, iv) {
        return aesCrypt(data, mode, key, iv, false);
      },
      randomBytes: function (size) {
        var out = new Uint8Array(size || 16);
        for (var i = 0; i < out.length; i++) {
          out[i] = Math.floor(Math.random() * 256);
        }
        return makeBuffer(out);
      },
      rsaEncrypt: function () {
        throw new Error('utils.crypto.rsaEncrypt 本宿主未实现');
      },
    },
  };

  // ---------- request：同步 _http + 同步回调 ----------
  function lxRequest(url, options, callback) {
    if (typeof options === 'function') { callback = options; options = {}; }
    options = options || {};
    callback = callback || function () {};
    try {
      var headers = {};
      var srcHeaders = options.headers || {};
      Object.keys(srcHeaders).forEach(function (k) {
        headers[k] = String(srcHeaders[k]);
      });
      function hasHeader(name) {
        return Object.keys(headers).some(function (k) {
          return k.toLowerCase() === name;
        });
      }
      var body = null;
      if (options.form && typeof options.form === 'object') {
        body = Object.keys(options.form).map(function (k) {
          return encodeURIComponent(k) + '=' +
            encodeURIComponent(options.form[k]);
        }).join('&');
        if (!hasHeader('content-type')) {
          headers['Content-Type'] = 'application/x-www-form-urlencoded';
        }
      } else if (options.body != null) {
        if (typeof options.body === 'string') {
          body = options.body;
        } else {
          body = JSON.stringify(options.body);
          if (!hasHeader('content-type')) {
            headers['Content-Type'] = 'application/json';
          }
        }
      }
      var timeout = options.timeout > 0 ? options.timeout : 15000;
      if (timeout > 30000) timeout = 30000;
      var res = _http(String(url), {
        method: String(options.method || 'GET').toLowerCase(),
        headers: headers,
        body: body,
        timeout: timeout,
      });
      var text = res && res.content != null ? String(res.content) : '';
      var respHeaders = (res && res.headers) || {};
      var parsed = text;
      var ct = '';
      Object.keys(respHeaders).forEach(function (k) {
        if (k.toLowerCase() === 'content-type') ct = String(respHeaders[k]);
      });
      var trimmed = text.trim();
      if (ct.indexOf('json') >= 0 || trimmed.charAt(0) === '{' ||
          trimmed.charAt(0) === '[') {
        try { parsed = JSON.parse(text); } catch (e) { parsed = text; }
      }
      var resp = {
        statusCode: res ? res.code : 0,
        headers: respHeaders,
        body: parsed,
      };
      if (!resp.statusCode) {
        callback(new Error('网络请求失败: ' + url), resp, parsed);
      } else {
        callback(null, resp, parsed);
      }
    } catch (e) {
      callback(e instanceof Error ? e : new Error(String(e)), null, null);
    }
  }

  // ---------- 缺失全局垫片（QuickJS 无定时器/fetch/URL/atob） ----------
  var timerSeq = 0, timerFired = 0;
  var timers = {};
  function schedule(fn, args, repeat) {
    var id = ++timerSeq;
    timers[id] = true;
    var fire = function () {
      if (!timers[id]) return;
      if (++timerFired > 500) return;
      try { fn.apply(null, args); } catch (e) {
        console.error('[lx] timer error: ' + (e && e.message || e));
      }
      if (repeat && timers[id] && timerFired <= 500) {
        Promise.resolve().then(fire);
      }
    };
    Promise.resolve().then(fire);
    return id;
  }
  if (typeof globalThis.setTimeout !== 'function') {
    globalThis.setTimeout = function (fn, ms) {
      var args = Array.prototype.slice.call(arguments, 2);
      return typeof fn === 'function' ? schedule(fn, args, false) : 0;
    };
    globalThis.clearTimeout = function (id) { delete timers[id]; };
    globalThis.setInterval = function (fn, ms) {
      var args = Array.prototype.slice.call(arguments, 2);
      return typeof fn === 'function' ? schedule(fn, args, true) : 0;
    };
    globalThis.clearInterval = globalThis.clearTimeout;
  }
  if (typeof globalThis.atob !== 'function') {
    globalThis.atob = function (s) { return bufToString(b64Decode(s), 'binary'); };
    globalThis.btoa = function (s) { return b64Encode(toBytes(s, 'binary')); };
  }
  if (typeof globalThis.fetch !== 'function') {
    globalThis.fetch = function (url, options) {
      options = options || {};
      return new Promise(function (resolve, reject) {
        lxRequest(url, {
          method: options.method || 'GET',
          headers: options.headers || {},
          body: options.body,
          timeout: options.timeout,
        }, function (err, resp) {
          if (err && !resp) return reject(err);
          var text = typeof resp.body === 'string'
            ? resp.body : JSON.stringify(resp.body);
          resolve({
            ok: resp.statusCode >= 200 && resp.statusCode < 300,
            status: resp.statusCode,
            headers: {
              get: function (name) {
                var v = null;
                Object.keys(resp.headers).forEach(function (k) {
                  if (k.toLowerCase() === String(name).toLowerCase()) {
                    v = resp.headers[k];
                  }
                });
                return v;
              },
            },
            text: function () { return Promise.resolve(text); },
            json: function () {
              return Promise.resolve(
                typeof resp.body === 'string' ? JSON.parse(text) : resp.body);
            },
          });
        });
      });
    };
  }
  if (typeof globalThis.URLSearchParams !== 'function') {
    globalThis.URLSearchParams = function (init) {
      this._pairs = [];
      var self = this;
      if (typeof init === 'string') {
        init.replace(/^\?/, '').split('&').forEach(function (part) {
          if (!part) return;
          var i = part.indexOf('=');
          self._pairs.push([
            decodeURIComponent(i < 0 ? part : part.slice(0, i)),
            decodeURIComponent(i < 0 ? '' : part.slice(i + 1)),
          ]);
        });
      } else if (init && typeof init === 'object') {
        Object.keys(init).forEach(function (k) {
          self._pairs.push([k, String(init[k])]);
        });
      }
    };
    URLSearchParams.prototype.get = function (k) {
      for (var i = 0; i < this._pairs.length; i++) {
        if (this._pairs[i][0] === k) return this._pairs[i][1];
      }
      return null;
    };
    URLSearchParams.prototype.set = function (k, v) {
      this._pairs = this._pairs.filter(function (p) { return p[0] !== k; });
      this._pairs.push([k, String(v)]);
    };
    URLSearchParams.prototype.append = function (k, v) {
      this._pairs.push([k, String(v)]);
    };
    URLSearchParams.prototype.toString = function () {
      return this._pairs.map(function (p) {
        return encodeURIComponent(p[0]) + '=' + encodeURIComponent(p[1]);
      }).join('&');
    };
  }
  if (typeof globalThis.URL !== 'function') {
    globalThis.URL = function (url, base) {
      var full = String(url);
      if (base && !/^[a-z][a-z0-9+.-]*:/i.test(full)) {
        full = String(base).replace(/\/[^/]*$/, '/') + full.replace(/^\//, '');
      }
      var m = full.match(/^([a-z][a-z0-9+.-]*:)\/\/([^/?#]*)([^?#]*)(\?[^#]*)?(#.*)?$/i);
      if (!m) throw new Error('Invalid URL: ' + url);
      this.protocol = m[1];
      this.host = m[2];
      this.hostname = m[2].split(':')[0];
      this.pathname = m[3] || '/';
      this.search = m[4] || '';
      this.hash = m[5] || '';
      this.origin = this.protocol + '//' + this.host;
      this.href = full;
      this.searchParams = new URLSearchParams(this.search);
    };
    URL.prototype.toString = function () { return this.href; };
  }

  // ---------- lx 宿主对象 ----------
  globalThis.lx = {
    EVENT_NAMES: {
      inited: 'inited',
      request: 'request',
      updateAlert: 'updateAlert',
    },
    env: 'mobile',
    version: '2.0.0',
    currentScriptInfo: globalThis.__lxScriptInfo || {},
    request: lxRequest,
    on: function (eventName, handler) {
      if (eventName === 'request') __lx.handler = handler;
    },
    send: function (eventName, data) {
      if (eventName === 'inited') __lx.inited = data || {};
      else if (eventName === 'updateAlert') __lx.updateAlert = data || {};
    },
    utils: utils,
  };
})();
''';
