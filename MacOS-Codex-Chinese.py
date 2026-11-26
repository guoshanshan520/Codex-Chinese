#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Codex 桌面版 中文界面修复（macOS）

Codex 桌面包自带简体中文资源，但界面是否启用由 Statsig 的远程开关
enable_i18n 控制。远程配置拉不到、或缓存键变化时，界面回落英文。

本脚本通过 Chrome DevTools Protocol 连到 Codex 页面，在 Statsig 评估缓存里
把 enable_i18n 写成 true。

设计要点
--------
1. 不硬编码 Layer 编号：扫描缓存中所有含 enable_i18n 的层与动态配置，逐个打开。
   这样不依赖特定平台或版本的具体编号。
2. 缓存为空时先「内存播种」：把 Statsig 内存里已算好的评估结果落盘，再打补丁。
3. 写完刷新页面复查，被覆盖就自动再写一遍，避免「假成功」。
4. 默认不杀进程：应用在运行就直接拒绝，由你自己保存并退出。加 --auto-restart
   才会自动退出并在结束后重启。
5. 通过 Info.plist 校验 Bundle ID，并用 CFBundleExecutable 取真实可执行文件名，
   不猜二进制叫什么。

要求：macOS + 系统自带 python3（随 Xcode Command Line Tools 安装）

用法::

    python3 Codex-Chinese-macOS.py --inspect    # 只读，先看能不能扫到开关
    python3 Codex-Chinese-macOS.py              # 正式修复
    python3 Codex-Chinese-macOS.py --help
"""

import argparse
import base64
import hashlib
import json
import os
import re
import socket
import struct
import subprocess
import sys
import time
import urllib.request
from urllib.parse import urlsplit

# ------------------------------------------------------------------ 常量 ----

CACHE_PREFIX = "statsig.cached.evaluations."

APP_CANDIDATES = [
    "/Applications/Codex.app",
    "/Applications/ChatGPT.app",
    os.path.expanduser("~/Applications/Codex.app"),
    os.path.expanduser("~/Applications/ChatGPT.app"),
]

ACCEPTED_BUNDLE_IDS = {
    "com.openai.codex",
    "com.openai.chat",
}

DEFAULT_LAYER = "72216192"

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
MAX_FRAME_BYTES = 16 * 1024 * 1024

# ------------------------------------------------------------ 页面内脚本 ----
# 在 Codex 页面里执行，返回 JSON 字符串。占位符在运行时替换。

PAGE_SCRIPT = r'''
(function () {
  var MODE = '__MODE__';
  var PREFIX = '__PREFIX__';
  var FORCED = __FORCED__;
  var ALLOW_SYNTHETIC = __ALLOW_SYNTHETIC__;

  var out = {
    mode: MODE,
    ok: false,
    currentKey: null,
    keyCount: 0,
    seededFromMemory: false,
    bootstrapCreated: false,
    findings: [],
    actions: [],
    diagnostics: {},
    note: ''
  };

  function has(o, k) { return Object.prototype.hasOwnProperty.call(o, k); }
  function isArr(v) { return Object.prototype.toString.call(v) === '[object Array]'; }

  function getClient() {
    try {
      var S = window.__STATSIG__ || (typeof globalThis !== 'undefined' ? globalThis.__STATSIG__ : null);
      if (!S) return null;
      if (S.firstInstance) return S.firstInstance;
      if (typeof S.instance === 'function') return S.instance();
      if (S.instances && S.instances.length) return S.instances[0];
      return null;
    } catch (e) { return null; }
  }

  function cacheKeys() {
    var keys = [];
    try {
      for (var i = 0; i < localStorage.length; i++) {
        var k = localStorage.key(i);
        if (k && k.indexOf(PREFIX) === 0) keys.push(k);
      }
    } catch (e) {}
    return keys;
  }

  function fullKey(raw) {
    if (raw == null) return null;
    var s = String(raw);
    return s.indexOf(PREFIX) === 0 ? s : PREFIX + s;
  }

  var client = getClient();
  var currentKey = null;
  if (client) {
    try {
      var ctx = client.getContext();
      var ad = client.dataAdapter || client._dataAdapter;
      if (ad && ad._getCacheKey) currentKey = fullKey(ad._getCacheKey(ctx.user));
    } catch (e) { out.note += 'key:' + e.message + ';'; }
  }

  var keys = cacheKeys();

  if (!keys.length && client && MODE === 'patch') {
    try {
      var c1 = client.getContext();
      var d1 = client.dataAdapter || client._dataAdapter;
      var ck = (d1 && d1._getCacheKey) ? fullKey(d1._getCacheKey(c1.user)) : currentKey;
      var snap = null;
      if (d1 && typeof d1.getDataSync === 'function') snap = d1.getDataSync(c1.user);
      if (snap && snap.data) {
        localStorage.setItem(ck, JSON.stringify(snap));
        out.seededFromMemory = true;
      } else if (c1.values && c1.values.has_updates === true) {
        localStorage.setItem(ck, JSON.stringify({
          source: 'Memory',
          data: JSON.stringify(c1.values),
          receivedAt: Date.now(),
          stableID: c1.stableID != null ? c1.stableID : null,
          fullUserHash: null
        }));
        out.seededFromMemory = true;
      }
      if (out.seededFromMemory) {
        if (!currentKey) currentKey = ck;
        keys = cacheKeys();
      }
    } catch (e) { out.note += 'seed:' + e.message + ';'; }
  }

  if (!keys.length && ALLOW_SYNTHETIC && currentKey) {
    var names = (FORCED && FORCED.length) ? FORCED : ['__DEFAULT_LAYER__'];
    var payload = {
      response_format: 'init-v2',
      feature_gates: {},
      dynamic_configs: {},
      param_stores: {},
      sdk_flags: {},
      layer_configs: {},
      values: {},
      exposures: {},
      has_updates: true,
      time: Date.now()
    };
    for (var n = 0; n < names.length; n++) {
      var idx = String(n);
      payload.values[idx] = { enable_i18n: true, locale_source: 'SYSTEM' };
      payload.layer_configs[String(names[n])] = {
        v: idx, r: 'codex-zh-local', s: [], is_device_based: true
      };
    }
    try {
      localStorage.setItem(currentKey, JSON.stringify({
        source: 'Bootstrap',
        data: JSON.stringify(payload),
        receivedAt: Date.now(),
        stableID: null,
        fullUserHash: null
      }));
      out.bootstrapCreated = true;
      keys = cacheKeys();
    } catch (e) { out.note += 'bootstrap:' + e.message + ';'; }
  }

  out.currentKey = currentKey;
  out.keyCount = keys.length;

  if (!keys.length) {
    var diag = {
      origin: '', href: '', totalStorageKeys: 0,
      hasRoot: false, hasClient: false, status: '',
      hasContextValues: false, contextHasUpdates: false, layerState: null
    };
    try { diag.origin = String(location.origin || ''); } catch (e) {}
    try { diag.href = String(location.href || ''); } catch (e) {}
    try { diag.totalStorageKeys = localStorage.length; } catch (e) {}
    try {
      diag.hasRoot = !!(window.__STATSIG__);
      var c2 = getClient();
      diag.hasClient = !!c2;
      if (c2) {
        diag.status = String(c2.loadingStatus || '');
        var ctx2 = c2.getContext();
        diag.hasContextValues = !!ctx2.values;
        diag.contextHasUpdates = !!(ctx2.values && ctx2.values.has_updates === true);
        if (typeof c2.getLayer === 'function') {
          var probeName = (FORCED && FORCED.length) ? String(FORCED[0]) : '__DEFAULT_LAYER__';
          var lay = c2.getLayer(probeName, { disableExposureLog: true });
          if (lay) diag.layerState = String(lay.get('enable_i18n', 'missing'));
        }
      }
    } catch (e) {}
    out.diagnostics = diag;
    return JSON.stringify(out);
  }

  function resolveValue(payload, node) {
    if (!node || typeof node !== 'object') return null;
    if (node.v != null && payload.values && payload.values[String(node.v)] &&
        typeof payload.values[String(node.v)] === 'object') {
      return payload.values[String(node.v)];
    }
    if (node.value && typeof node.value === 'object') return node.value;
    if (node.__value && typeof node.__value === 'object') return node.__value;
    return node;
  }

  function scanPayload(payload) {
    var hits = [];
    if (!payload || typeof payload !== 'object') return hits;

    function walk(bucket, kind) {
      if (!bucket || typeof bucket !== 'object' || isArr(bucket)) return;
      for (var name in bucket) {
        if (!has(bucket, name)) continue;
        var t = resolveValue(payload, bucket[name]);
        if (!t || typeof t !== 'object') continue;
        if (has(t, 'enable_i18n')) {
          hits.push({ kind: kind, name: String(name), value: t.enable_i18n === true });
        }
      }
    }

    walk(payload.layer_configs, 'layer');
    walk(payload.dynamic_configs, 'config');
    return hits;
  }

  function insertNames(payload, names) {
    if (!names || !names.length) return false;
    if (!payload.layer_configs || typeof payload.layer_configs !== 'object' || isArr(payload.layer_configs)) {
      payload.layer_configs = {};
    }
    if (!payload.values || typeof payload.values !== 'object' || isArr(payload.values)) {
      payload.values = {};
    }
    var maxIdx = -1;
    for (var vk in payload.values) {
      if (!has(payload.values, vk)) continue;
      var num = parseInt(vk, 10);
      if (!isNaN(num) && num > maxIdx) maxIdx = num;
    }
    var inserted = false;
    for (var i = 0; i < names.length; i++) {
      var nm = String(names[i]);
      if (has(payload.layer_configs, nm)) continue;
      var idx = String(++maxIdx);
      payload.values[idx] = { enable_i18n: true, locale_source: 'SYSTEM' };
      payload.layer_configs[nm] = { v: idx, r: 'codex-zh-local', s: [], is_device_based: true };
      inserted = true;
    }
    if (inserted && !payload.response_format) payload.response_format = 'init-v2';
    return inserted;
  }

  function patchPayload(payload) {
    var res = { hits: [], changed: false, inserted: false };
    if (!payload || typeof payload !== 'object') return res;

    res.hits = scanPayload(payload);

    if (!res.hits.length && MODE === 'patch' && FORCED && FORCED.length) {
      if (insertNames(payload, FORCED)) {
        res.inserted = true;
        res.changed = true;
        res.hits = scanPayload(payload);
      }
      return res;
    }

    if (MODE === 'scan') return res;

    for (var i = 0; i < res.hits.length; i++) {
      var hit = res.hits[i];
      var bucket = hit.kind === 'config' ? payload.dynamic_configs : payload.layer_configs;
      var t = resolveValue(payload, bucket[hit.name]);
      if (!t) continue;
      if (t.enable_i18n !== true) { t.enable_i18n = true; res.changed = true; }
      if (!has(t, 'locale_source')) { t.locale_source = 'SYSTEM'; res.changed = true; }
    }
    return res;
  }

  function handleKey(key) {
    var act = { key: key, result: 'unknown', hitList: [] };
    var raw;
    try { raw = localStorage.getItem(key); } catch (e) { act.result = 'read-error'; return act; }
    if (raw == null) { act.result = 'missing'; return act; }

    var w;
    try { w = JSON.parse(raw); } catch (e) { act.result = 'bad-json'; return act; }
    if (!w || typeof w !== 'object' || !has(w, 'data')) { act.result = 'not-statsig-cache'; return act; }

    var isStr = typeof w.data === 'string';
    var p;
    try { p = isStr ? JSON.parse(w.data) : w.data; } catch (e) { act.result = 'bad-payload'; return act; }

    var r = patchPayload(p);
    act.hitList = r.hits;

    if (!r.hits.length) { act.result = 'no-enable-i18n'; return act; }
    if (MODE === 'scan') { act.result = 'found'; return act; }
    if (!r.changed) { act.result = 'already-true'; return act; }

    w.source = w.source || 'Bootstrap';
    w.data = isStr ? JSON.stringify(p) : p;
    w.receivedAt = Date.now();

    try { localStorage.setItem(key, JSON.stringify(w)); }
    catch (e) { act.result = 'write-error'; return act; }

    act.result = r.inserted ? 'inserted' : 'patched';
    return act;
  }

  var order = [];
  if (currentKey && keys.indexOf(currentKey) !== -1) order.push(currentKey);
  for (var i2 = 0; i2 < keys.length; i2++) {
    if (keys[i2] !== currentKey) order.push(keys[i2]);
  }

  for (var q = 0; q < order.length; q++) {
    var item = handleKey(order[q]);
    if (order[q] === currentKey) out.findings = item.hitList;
    out.actions.push({ key: item.key, result: item.result, hits: item.hitList.length });
    if (item.result === 'patched' || item.result === 'inserted' || item.result === 'already-true') {
      out.ok = true;
    }
  }

  if (!out.findings.length) {
    for (var m = 0; m < out.actions.length; m++) {
      if (out.actions[m].hits > 0) {
        out.findings = [{ kind: 'other', name: out.actions[m].key, value: out.ok }];
        break;
      }
    }
  }

  if (MODE === 'scan') {
    out.ok = out.findings.length > 0 &&
      out.findings.every(function (h) { return h.value === true; });
  }

  return JSON.stringify(out);
})()
'''

# --------------------------------------------------------------- 输出辅助 ----

class Paint:
    def __init__(self):
        self.on = sys.stdout.isatty()

    def _w(self, code, text):
        return "\033[%sm%s\033[0m" % (code, text) if self.on else text

    def dim(self, t):
        return self._w("2", t)

    def cyan(self, t):
        return self._w("36", t)

    def green(self, t):
        return self._w("32", t)

    def yellow(self, t):
        return self._w("33", t)

    def red(self, t):
        return self._w("31", t)

    def bold(self, t):
        return self._w("1", t)


P = Paint()


def step(msg):
    print("\n" + P.cyan("==> " + msg))


def ok(msg):
    print("    " + P.green("[OK]") + " " + msg)


def warn(msg):
    print("    " + P.yellow("[!]") + "  " + msg)


def bad(msg):
    print("    " + P.red("[X]") + "  " + msg)


# --------------------------------------------------------------- CDP 封装 ----

class CdpError(Exception):
    pass


class Cdp:
    """极简 CDP 客户端：手写 WebSocket 握手与帧编解码，只依赖标准库。"""

    def __init__(self, url, timeout=30.0):
        parts = urlsplit(url)
        if parts.scheme != "ws":
            raise CdpError("调试地址协议不是 ws")
        if parts.hostname not in ("127.0.0.1", "localhost"):
            raise CdpError("拒绝连接非本机调试地址")

        self.timeout = timeout
        self.seq = 0
        self.buf = b""

        port = parts.port or 80
        path = parts.path + (("?" + parts.query) if parts.query else "")
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=timeout)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.sock.settimeout(timeout)
        self._handshake(path, port)

    def _recv_exact(self, count):
        data = b""
        while len(data) < count:
            chunk = self.sock.recv(count - len(data))
            if not chunk:
                raise CdpError("调试连接意外关闭")
            data += chunk
        return data

    def _handshake(self, path, port):
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        request = (
            "GET %s HTTP/1.1\r\n"
            "Host: 127.0.0.1:%d\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            "Sec-WebSocket-Key: %s\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n" % (path, port, key)
        )
        self.sock.sendall(request.encode("ascii"))

        header = b""
        while not header.endswith(b"\r\n\r\n"):
            header += self._recv_exact(1)
            if len(header) > 16384:
                raise CdpError("WebSocket 响应头过长")

        expected = base64.b64encode(
            hashlib.sha1((key + WS_GUID).encode("ascii")).digest()
        ).decode("ascii")

        text = header.decode("latin1")
        if not text.startswith("HTTP/1.1 101"):
            first = text.split("\r\n", 1)[0]
            raise CdpError("WebSocket 握手被拒绝: %s" % first)
        if expected not in text:
            raise CdpError("WebSocket 握手校验失败（Accept 不匹配）")

    def _send_frame(self, opcode, payload):
        mask = os.urandom(4)
        length = len(payload)
        head = bytes([0x80 | opcode])
        if length < 126:
            head += bytes([0x80 | length])
        elif length < 65536:
            head += bytes([0x80 | 126]) + struct.pack("!H", length)
        else:
            head += bytes([0x80 | 127]) + struct.pack("!Q", length)
        body = bytes(v ^ mask[i % 4] for i, v in enumerate(payload))
        self.sock.sendall(head + mask + body)

    def _recv_frame(self):
        b1, b2 = self._recv_exact(2)
        fin = bool(b1 & 0x80)
        opcode = b1 & 0x0F
        masked = bool(b2 & 0x80)
        length = b2 & 0x7F

        if length == 126:
            length = struct.unpack("!H", self._recv_exact(2))[0]
        elif length == 127:
            length = struct.unpack("!Q", self._recv_exact(8))[0]

        if length > MAX_FRAME_BYTES:
            raise CdpError("调试响应过大")

        mask = self._recv_exact(4) if masked else None
        data = self._recv_exact(length) if length else b""
        if mask:
            data = bytes(v ^ mask[i % 4] for i, v in enumerate(data))
        return fin, opcode, data

    def _recv_message(self):
        chunks = []
        while True:
            fin, opcode, data = self._recv_frame()
            if opcode == 0x8:
                raise CdpError("调试连接已被页面关闭")
            if opcode == 0x9:
                self._send_frame(0xA, data)
                continue
            if opcode == 0xA:
                continue
            if opcode not in (0x0, 0x1):
                continue
            chunks.append(data)
            if fin:
                try:
                    return json.loads(b"".join(chunks).decode("utf-8"))
                except ValueError as exc:
                    raise CdpError("调试响应不是合法 JSON: %s" % exc)

    def call(self, method, params=None, timeout=None):
        self.seq += 1
        mid = self.seq
        payload = json.dumps(
            {"id": mid, "method": method, "params": params or {}},
            ensure_ascii=False,
        ).encode("utf-8")
        self._send_frame(0x1, payload)

        budget = timeout or self.timeout
        deadline = time.monotonic() + budget
        while True:
            if time.monotonic() > deadline:
                raise CdpError("等待 %s 响应超时" % method)
            self.sock.settimeout(max(0.5, deadline - time.monotonic()))
            msg = self._recv_message()
            if msg.get("id") == mid:
                if "error" in msg:
                    raise CdpError("CDP 错误: %s" % msg["error"])
                return msg

    def evaluate(self, expression, await_promise=True, timeout=None):
        msg = self.call(
            "Runtime.evaluate",
            {
                "expression": expression,
                "awaitPromise": bool(await_promise),
                "returnByValue": True,
                "userGesture": True,
            },
            timeout=timeout,
        )
        result = msg.get("result") or {}
        if "exceptionDetails" in result:
            detail = result["exceptionDetails"]
            text = detail.get("text") or "页面脚本异常"
            desc = (detail.get("exception") or {}).get("description")
            raise CdpError("页面脚本异常: %s%s" % (text, ("\n" + desc) if desc else ""))
        inner = result.get("result") or {}
        return inner.get("value")

    def close(self):
        try:
            self._send_frame(0x8, b"")
        except Exception:
            pass
        try:
            self.sock.close()
        except Exception:
            pass


# ------------------------------------------------------------------ 工具 ----

def sh(cmd):
    try:
        done = subprocess.run(cmd, capture_output=True, text=True)
        return done.returncode, (done.stdout or ""), (done.stderr or "")
    except FileNotFoundError:
        return 127, "", "命令不存在: %s" % cmd[0]


def read_plist(app, key):
    code, out, _ = sh(["/usr/libexec/PlistBuddy", "-c", "Print :%s" % key,
                       os.path.join(app, "Contents", "Info.plist")])
    return out.strip() if code == 0 else ""


def find_app(explicit):
    if explicit:
        path = os.path.realpath(os.path.expanduser(explicit))
        return path if os.path.isdir(path) else None
    for candidate in APP_CANDIDATES:
        if candidate and os.path.isdir(candidate):
            return candidate
    code, out, _ = sh(["/bin/ls", "-d", "/Applications"])
    if code == 0 and os.path.isdir("/Applications"):
        for entry in sorted(os.listdir("/Applications")):
            if re.search(r"codex|chatgpt", entry, re.I) and entry.endswith(".app"):
                return os.path.join("/Applications", entry)
    return None


def app_pids(app):
    macos_dir = os.path.join(app, "Contents", "MacOS") + os.sep
    code, out, _ = sh(["pgrep", "-f", re.escape(macos_dir)])
    if code != 0 or not out.strip():
        return []
    return [int(x) for x in out.split() if x.strip().isdigit()]


def quit_app(app, display_name, timeout=16.0):
    pids = app_pids(app)
    if not pids:
        ok("应用当前没有运行")
        return

    sh(["osascript", "-e", 'tell application "%s" to quit' % display_name])
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not app_pids(app):
            ok("已退出（%d 个进程）" % len(pids))
            return
        time.sleep(0.5)

    warn("优雅退出超时，发送 SIGTERM")
    for pid in app_pids(app):
        sh(["kill", "-TERM", str(pid)])
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if not app_pids(app):
            ok("进程已退出")
            return
        time.sleep(0.4)

    warn("仍未退出，发送 SIGKILL")
    for pid in app_pids(app):
        sh(["kill", "-9", str(pid)])
    time.sleep(1.2)
    if app_pids(app):
        raise RuntimeError("无法结束应用进程，请手动退出后重试")
    ok("进程已强制结束")


def free_port(preferred):
    if preferred:
        with socket.socket() as probe:
            try:
                probe.bind(("127.0.0.1", preferred))
            except OSError:
                raise RuntimeError("端口 %d 已被占用，换一个或留空自动挑选" % preferred)
        return preferred
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def launch_with_port(app, port):
    origins = "http://127.0.0.1:%d,http://localhost:%d" % (port, port)
    code, _, err = sh([
        "/usr/bin/open", "-a", app, "--args",
        "--remote-debugging-port=%d" % port,
        "--remote-allow-origins=%s" % origins,
    ])
    if code != 0:
        raise RuntimeError("启动失败: %s" % (err.strip() or "open 返回非零"))


def launch_normal(app):
    sh(["/usr/bin/open", "-a", app])


def http_json(url, timeout=3.0):
    with urllib.request.urlopen(url, timeout=timeout) as response:
        return json.load(response)


def pick_page(targets):
    pages = [
        t for t in targets
        if t.get("type") == "page" and t.get("webSocketDebuggerUrl")
    ]
    if not pages:
        return None
    for page in pages:
        if str(page.get("url", "")).startswith("app://-/index.html"):
            return page
    for page in pages:
        if str(page.get("url", "")).startswith("app://"):
            return page
    return pages[0]


def wait_for_page(port, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            targets = http_json("http://127.0.0.1:%d/json/list" % port)
            page = pick_page(targets if isinstance(targets, list) else [targets])
            if page:
                return page
        except (OSError, ValueError):
            pass
        time.sleep(0.5)
    return None


def wait_statsig_ready(cdp, seconds):
    probe = (
        "(function(){try{var S=window.__STATSIG__;if(!S)return false;"
        "var c=S.firstInstance||(S.instances&&S.instances[0]);"
        "return !!(c&&c.loadingStatus==='Ready');}catch(e){return false;}})()"
    )
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            if cdp.evaluate(probe, await_promise=False, timeout=8):
                return True
        except (CdpError, OSError):
            pass
        time.sleep(0.6)
    return False


def build_expression(mode, forced, allow_synthetic):
    return (
        PAGE_SCRIPT
        .replace("__MODE__", mode)
        .replace("__PREFIX__", CACHE_PREFIX)
        .replace("__FORCED__", json.dumps(forced))
        .replace("__ALLOW_SYNTHETIC__", "true" if allow_synthetic else "false")
        .replace("__DEFAULT_LAYER__", DEFAULT_LAYER)
    )


def run_report(cdp, mode, forced, allow_synthetic, timeout=40):
    text = cdp.evaluate(build_expression(mode, forced, allow_synthetic),
                        await_promise=False, timeout=timeout)
    if not text:
        raise CdpError("页面没有返回结果")
    return json.loads(text)


def show_report(report, title):
    print("\n" + P.dim("  --- %s ---" % title))
    print("  当前缓存键 : %s" % (report.get("currentKey") or "(未取到)"))
    print("  缓存键总数 : %d" % report.get("keyCount", 0))
    print("  命中开关   : %d" % len(report.get("findings") or []))
    if report.get("seededFromMemory"):
        print(P.dim("  已从 Statsig 内存播种缓存"))
    if report.get("bootstrapCreated"):
        print(P.dim("  已创建最小 i18n 缓存"))

    for hit in report.get("findings") or []:
        print("   - [%s] %s  enable_i18n = %s" % (hit["kind"], hit["name"], hit["value"]))

    for act in report.get("actions") or []:
        key = act["key"]
        short = key if len(key) <= 46 else key[:20] + "..." + key[-20:]
        print(P.dim("   · %s  =>  %s" % (short, act["result"])))

    if report.get("note"):
        print(P.dim("   备注: %s" % report["note"]))


# ------------------------------------------------------------------ 主流程 ----

def parse_args(argv):
    ap = argparse.ArgumentParser(
        description="为 macOS 上的 Codex 写入中文界面开关",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "示例:\n"
            "  python3 Codex-Chinese-macOS.py --inspect\n"
            "  python3 Codex-Chinese-macOS.py --auto-restart\n"
            "  python3 Codex-Chinese-macOS.py --layer 72216192 --bootstrap\n"
        ),
    )
    ap.add_argument("--app", default="", help="Codex 应用路径，默认自动在 /Applications 里找")
    ap.add_argument("--bundle-id", default="", help="覆盖期望的 Bundle ID")
    ap.add_argument("--port", type=int, default=0, help="调试端口，默认自动挑选空闲端口")
    ap.add_argument("--timeout", type=int, default=90, help="等待页面就绪的秒数，默认 90")
    ap.add_argument("--layer", action="append", default=[], help="扫描不到时强制插入该层名，可重复")
    ap.add_argument("--inspect", action="store_true", help="只读，扫描并打印，不写入")
    ap.add_argument("--keep", action="store_true", help="结束后保留带调试端口的实例，不自动重启")
    ap.add_argument("--auto-restart", action="store_true", help="应用在运行时自动退出，结束后自动重启")
    ap.add_argument("--bootstrap", action="store_true", help="缓存为空时创建最小 i18n 缓存")
    ap.add_argument("--yes", "-y", action="store_true", help="跳过确认")
    return ap.parse_args(argv)


def main(argv):
    args = parse_args(argv)

    print("\n" + P.dim("=" * 52))
    print(" " + P.bold("Codex 桌面版 中文界面修复（macOS）"))
    print(P.dim("=" * 52))

    if sys.platform != "darwin":
        bad("当前系统是 %s，本脚本只适用于 macOS。" % sys.platform)
        print("  Windows 请使用 Codex-Chinese.ps1")
        return 1

    if sys.version_info < (3, 6):
        bad("需要 Python 3.6 以上，当前是 %s" % sys.version.split()[0])
        return 1

    step("定位应用")
    app = find_app(args.app)
    if not app:
        bad("没有在 /Applications 里找到 Codex.app 或 ChatGPT.app")
        print("  用 --app 指定实际路径")
        return 1

    exe_name = read_plist(app, "CFBundleExecutable")
    bundle_id = read_plist(app, "CFBundleIdentifier")
    display_name = os.path.basename(app)[:-4]

    ok("应用路径 %s" % app)
    ok("Bundle ID %s" % (bundle_id or "(读不到)"))
    ok("可执行文件 %s" % (exe_name or "(读不到)"))

    if not exe_name:
        bad("读不到 CFBundleExecutable，无法确认可执行文件")
        return 1
    exe_path = os.path.join(app, "Contents", "MacOS", exe_name)
    if not os.path.isfile(exe_path):
        bad("可执行文件不存在: %s" % exe_path)
        return 1

    accepted = {args.bundle_id} if args.bundle_id else ACCEPTED_BUNDLE_IDS
    if bundle_id not in accepted:
        bad("Bundle ID 是 %s，不在允许列表里" % bundle_id)
        print("  预期: %s" % " 或 ".join(sorted(accepted)))
        print("  如果确认这是 Codex，可加 --bundle-id %s 跳过校验" % bundle_id)
        return 1
    ok("Bundle ID 校验通过")

    running = app_pids(app)
    if running:
        if not args.auto_restart:
            bad("%s 正在运行（%d 个进程）" % (display_name, len(running)))
            print("  请先完全退出 %s，再在本终端重新运行。" % display_name)
            print("  或者加 --auto-restart，让脚本自动退出并重启。")
            return 1
        if not args.yes:
            print("\n  " + P.yellow("即将退出 %s，请先保存未完成的工作。" % display_name))
            try:
                answer = input("  继续？输入 y 确认: ").strip()
            except EOFError:
                answer = ""
            if not re.match(r"^(y|yes)$", answer, re.I):
                print(P.dim("  已取消。"))
                return 0
        step("退出正在运行的应用")
        quit_app(app, display_name)

    step("准备调试端口")
    port = free_port(args.port)
    ok("使用端口 %d" % port)

    step("以调试模式启动")
    launch_with_port(app, port)
    ok("已发起启动")

    cdp = None
    check = None

    def restore_app():
        """无论成功失败，都把应用恢复成正常启动（不带调试端口）。"""
        if args.keep:
            step("按要求保留当前实例")
            print("\n  " + P.green("现在看一眼界面是不是中文了。"))
            print(P.dim("  当前实例带调试端口 %d，用完正常关闭即可。" % port))
            return
        step("恢复正常启动")
        try:
            quit_app(app, display_name)
            time.sleep(2)
            launch_normal(app)
            ok("应用已重新打开")
        except Exception as exc:  # noqa: BLE001
            warn("恢复启动失败: %s" % exc)

    try:
        step("等待调试端口就绪")
        page = wait_for_page(port, args.timeout)
        if not page:
            bad("等了 %d 秒还没拿到调试目标" % args.timeout)
            print("  可访问 http://127.0.0.1:%d/json/list 手动确认" % port)
            return 1

        ok("页面 %s" % page.get("url", ""))
        cdp = Cdp(page["webSocketDebuggerUrl"], timeout=max(30, args.timeout))
        ok("调试通道已连接")

        step("等待 Statsig 进入 Ready")
        if wait_statsig_ready(cdp, min(30, args.timeout)):
            ok("Statsig 已就绪")
        else:
            warn("没等到 Ready，继续尝试")

        step("扫描缓存中的 enable_i18n 开关")
        scan = run_report(cdp, "scan", args.layer, False)
        show_report(scan, "扫描结果")

        if not scan.get("findings"):
            warn("缓存里没有找到任何 enable_i18n 开关")
            diag = scan.get("diagnostics") or {}
            if diag:
                print(P.dim("  诊断: " + json.dumps(diag, ensure_ascii=False)))
            print("  可能原因：")
            print("  1. 这个版本没有打包简体中文资源，开关机制不适用")
            print("  2. 缓存还没写出来，可加 --timeout 120 重试")
            print("  3. 层名变了，可用 --layer <层名> 配合 --bootstrap 强制插入")
            if not args.layer and not args.bootstrap:
                return 1

        if args.inspect:
            step("只读模式结束")
            print(P.yellow("  未写入任何内容。"))
            return 0

        step("写入中文开关（第 1 遍）")
        first = run_report(cdp, "patch", args.layer, args.bootstrap)
        show_report(first, "第 1 遍写入")
        if not first.get("ok"):
            warn("第 1 遍没有改动成功，刷新后再试")

        step("刷新页面")
        try:
            cdp.evaluate('location.reload(); "reloading"',
                         await_promise=False, timeout=8)
        except (CdpError, OSError):
            pass
        time.sleep(4)
        cdp.close()
        cdp = None

        step("重新连接")
        page = wait_for_page(port, 20)
        if not page:
            bad("刷新后无法重新连接调试通道")
            return 1
        cdp = Cdp(page["webSocketDebuggerUrl"], timeout=max(30, args.timeout))
        ok("已重新连接")

        wait_statsig_ready(cdp, min(25, args.timeout))

        step("复查 enable_i18n 是否保持")
        check = run_report(cdp, "scan", args.layer, False)
        show_report(check, "刷新后状态")

        if not check.get("ok"):
            warn("刷新后被覆盖了，再写一遍")
            run_report(cdp, "patch", args.layer, args.bootstrap)
            check = run_report(cdp, "scan", args.layer, False)
            show_report(check, "最终状态")

        if check.get("ok"):
            ok("enable_i18n 已经是 true")
        else:
            bad("enable_i18n 仍未生效")
            print("  可能原因：中文资源未打包，或缓存结构变了")

        return 0 if check.get("ok") else 1

    except (CdpError, OSError, RuntimeError) as exc:
        bad(str(exc))
        return 1

    finally:
        if cdp is not None:
            try:
                cdp.close()
            except Exception:  # noqa: BLE001
                pass
        restore_app()

        print("\n" + P.dim("=" * 52))
        if check is not None:
            if check.get("ok"):
                print(" " + P.green("完成：中文缓存已写入"))
                print(P.dim(" 如果界面还是英文，重跑一次；仍不行说明该版本没打包中文资源。"))
            else:
                print(" " + P.red("未完成：请把上面的输出发出来排查"))
        print(P.dim(" 只翻译桌面 UI，聊天正文和代码输出不在翻译范围内。"))
        print(P.dim("=" * 52) + "\n")


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        print("\n已中断。", file=sys.stderr)
        sys.exit(130)
    except Exception as exc:  # noqa: BLE001
        print("错误：%s" % exc, file=sys.stderr)
        sys.exit(1)
