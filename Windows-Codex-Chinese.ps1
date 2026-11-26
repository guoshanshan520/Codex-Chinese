<#
.SYNOPSIS
    Codex 桌面版中文界面修复脚本（独立实现，不依赖任何第三方脚本链）

.DESCRIPTION
    Codex 桌面包里已经带了简体中文资源，但界面是否启用由 Statsig 的远程开关
    enable_i18n 决定。远程配置拉不到、或者客户端缓存键变化时，界面就会回落英文。

    本脚本通过 Chrome DevTools Protocol 连到 Codex 页面，把 Statsig 评估缓存中
    目标 Layer 的 enable_i18n 写成 true，刷新验证后正常重启 Codex。

    只改本机 Codex 页面的 localStorage 缓存，不动安装文件，不读取 API Key、
    登录令牌或对话内容，不安装任何常驻组件。

.PARAMETER Port
    调试端口。0 表示自动挑选空闲端口（9230-9270）。

.PARAMETER Layer
    目标 Statsig Layer 名称，默认 72216192。

.PARAMETER TimeoutSeconds
    等待 Codex 页面就绪的最长秒数，默认 90。

.PARAMETER Inspect
    只读取并打印当前缓存状态，不写入、不重启。
    要求 Codex 已经带 --remote-debugging-port 在运行，脚本不会为此重启它。

.PARAMETER KeepDebugInstance
    写入并验证完成后，保留带调试端口的实例，方便立即核对界面，不自动重启。

.PARAMETER SkipProcessStop
    跳过「等待你退出 Codex」这一步（适用于你已经手动准备好了带调试端口的实例）。

.PARAMETER CurrentKeyOnly
    只修补当前缓存键，不处理同一前缀下遗留的其它历史缓存键。

.PARAMETER QuitTimeout
    等待你手动退出 Codex 的最长秒数，默认 120。

.PARAMETER SelfTest
    只做环境自检（定位 Codex 包 + 编译内嵌代码），不启动 Codex。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Codex-Chinese.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Codex-Chinese.ps1 -Inspect
#>

[CmdletBinding()]
param(
    [ValidateRange(0, 65535)]
    [int]$Port = 0,

    [ValidateRange(5, 300)]
    [int]$TimeoutSeconds = 90,

    [string]$Layer = '72216192',

    [string]$LayerHash = '4269166702',

    [switch]$Inspect,

    [switch]$KeepDebugInstance,

    [switch]$SkipProcessStop,

    [switch]$CurrentKeyOnly,

    [ValidateRange(10, 600)]
    [int]$QuitTimeout = 120,

    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$ProcessPattern = '^(ChatGPT|Codex|codex-command-runner|codex-windows-sandbox-service|codex-code-mode-host)$'
$CachePrefix = 'statsig.cached.evaluations.'

function Write-Step {
    param([string]$Message)
    Write-Host ''
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Message)
    Write-Host "    [OK] $Message" -ForegroundColor Green
}

function Write-Warn2 {
    param([string]$Message)
    Write-Host "    [!]  $Message" -ForegroundColor Yellow
}

function Write-Fail {
    param([string]$Message)
    Write-Host "    [X]  $Message" -ForegroundColor Red
}

# ---------------------------------------------------------------- 内嵌 C# ----
# 两个能力：极简 CDP WebSocket 客户端 + MSIX 应用带参数激活

$Source = @'
using System;
using System.Text;
using System.Net.WebSockets;
using System.Threading;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace CodexZh
{
    public static class Cdp
    {
        private static ClientWebSocket _ws;
        private static int _id = 0;

        public static bool IsOpen
        {
            get { return _ws != null && _ws.State == WebSocketState.Open; }
        }

        public static void Connect(string url, int timeoutMs)
        {
            Close();
            _ws = new ClientWebSocket();
            _ws.Options.Proxy = null;
            using (var cts = new CancellationTokenSource(timeoutMs))
            {
                _ws.ConnectAsync(new Uri(url), cts.Token).GetAwaiter().GetResult();
            }
        }

        public static void Close()
        {
            if (_ws == null) return;
            try
            {
                if (_ws.State == WebSocketState.Open)
                {
                    _ws.CloseAsync(WebSocketCloseStatus.NormalClosure, "bye", CancellationToken.None)
                       .Wait(2000);
                }
            }
            catch { }
            try { _ws.Dispose(); } catch { }
            _ws = null;
        }

        private static string Quote(string s)
        {
            var sb = new StringBuilder("\"");
            foreach (char c in s)
            {
                switch (c)
                {
                    case '"': sb.Append("\\\""); break;
                    case '\\': sb.Append("\\\\"); break;
                    case '\n': sb.Append("\\n"); break;
                    case '\r': sb.Append("\\r"); break;
                    case '\t': sb.Append("\\t"); break;
                    default:
                        if (c < 0x20) sb.Append("\\u").Append(((int)c).ToString("x4"));
                        else sb.Append(c);
                        break;
                }
            }
            sb.Append("\"");
            return sb.ToString();
        }

        public static string Call(string method, string paramsJson, int timeoutMs)
        {
            if (_ws == null || _ws.State != WebSocketState.Open)
                throw new InvalidOperationException("CDP 连接未建立。");

            int id = Interlocked.Increment(ref _id);
            string payload = "{\"id\":" + id + ",\"method\":" + Quote(method) + ",\"params\":" + paramsJson + "}";
            byte[] bytes = Encoding.UTF8.GetBytes(payload);

            var buffer = new byte[1 << 16];
            var sb = new StringBuilder();
            string idPrefix = "{\"id\":" + id;

            using (var cts = new CancellationTokenSource(timeoutMs))
            {
                _ws.SendAsync(new ArraySegment<byte>(bytes), WebSocketMessageType.Text, true, cts.Token)
                   .GetAwaiter().GetResult();

                while (true)
                {
                    sb.Length = 0;
                    WebSocketReceiveResult res;
                    do
                    {
                        res = _ws.ReceiveAsync(new ArraySegment<byte>(buffer), cts.Token)
                                 .GetAwaiter().GetResult();
                        if (res.MessageType == WebSocketMessageType.Close)
                            throw new InvalidOperationException("CDP 连接已被页面关闭。");
                        sb.Append(Encoding.UTF8.GetString(buffer, 0, res.Count));
                    }
                    while (!res.EndOfMessage);

                    string text = sb.ToString();
                    if (text.StartsWith(idPrefix, StringComparison.Ordinal)) return text;
                }
            }
        }

        public static string Eval(string expression, int timeoutMs)
        {
            string p = "{\"expression\":" + Quote(expression)
                     + ",\"returnByValue\":true,\"awaitPromise\":false,\"userGesture\":true}";
            return Call("Runtime.evaluate", p, timeoutMs);
        }
    }

    [ComImport]
    [Guid("2e941141-7f97-4756-ba1d-9decde894a3d")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IApplicationActivationManager
    {
        void ActivateApplication(string appUserModelId, string arguments, int options, out uint processId);
        void ActivateForFile(string appUserModelId, IntPtr itemArray, string verb, out uint processId);
        void ActivateForProtocol(string appUserModelId, IntPtr itemArray, out uint processId);
    }

    [ComImport]
    [Guid("45BA127D-10A8-46EA-8AB7-56EA9078943C")]
    public class ApplicationActivationManager { }

    public static class Launcher
    {
        public static uint Activate(string aumid, string args)
        {
            var mgr = (IApplicationActivationManager)new ApplicationActivationManager();
            uint pid;
            mgr.ActivateApplication(aumid, args, 0, out pid);
            return pid;
        }
    }
}
'@

if (-not ('CodexZh.Cdp' -as [type])) {
    Add-Type -TypeDefinition $Source -Language CSharp | Out-Null
}

# ------------------------------------------------------------ 通用小工具 ----

function Get-AncestorNames {
    $names = @()
    $cursor = $PID
    for ($i = 0; $i -lt 4; $i++) {
        $cur = Get-CimInstance Win32_Process -Filter "ProcessId=$cursor" -ErrorAction SilentlyContinue
        if (-not $cur) { break }
        $parentId = $cur.ParentProcessId
        if (-not $parentId -or $parentId -eq 0) { break }
        $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$parentId" -ErrorAction SilentlyContinue
        if (-not $parent) { break }
        $names += [System.IO.Path]::GetFileNameWithoutExtension($parent.Name)
        $cursor = $parentId
    }
    return $names
}

function Get-CodexProcesses {
    return @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match $ProcessPattern })
}

function Get-CodexMainProcesses {
    # 取「主界面进程」：排除渲染子进程与崩溃处理进程，避免把残留 helper 误判成应用还开着
    return @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -match $ProcessPattern -and
            $_.CommandLine -and
            $_.CommandLine -notmatch '--type=' -and
            $_.CommandLine -notmatch 'crashpad-handler'
        })
}

function Get-DebugPortFromProcess {
    param([object]$Process)

    if (-not $Process) { return 0 }
    $cmd = [string]$Process.CommandLine
    if ([string]::IsNullOrWhiteSpace($cmd)) { return 0 }

    $m = [regex]::Match($cmd, '--remote-debugging-port=(\d+)')
    if (-not $m.Success) { return 0 }
    return [int]$m.Groups[1].Value
}

function Test-CdpEndpoint {
    param([int]$DebugPort)

    if ($DebugPort -le 0) { return $false }
    try {
        $null = Invoke-RestMethod -Uri "http://127.0.0.1:$DebugPort/json/version" -TimeoutSec 2 -UseBasicParsing
        return $true
    } catch {
        return $false
    }
}

function Wait-CodexExited {
    param(
        [int]$Seconds = 120,
        [switch]$Quiet
    )

    $deadline = (Get-Date).AddSeconds($Seconds)
    $nextNotice = 5
    $elapsed = 0

    while ($true) {
        $main = @(Get-CodexMainProcesses)
        if ($main.Count -eq 0) {
            $leftover = @(Get-CodexProcesses)
            if ($leftover.Count -gt 0 -and -not $Quiet) {
                Write-Warn2 "主进程已退出，还有 $($leftover.Count) 个辅助进程残留，继续执行"
            }
            return $true
        }

        $left = [int][Math]::Max(0, ($deadline - (Get-Date)).TotalSeconds)
        if ($left -le 0) { return $false }

        if (-not $Quiet -and $elapsed -ge $nextNotice) {
            $nextNotice += 10
            Write-Host ("      仍在运行（{0} 个进程），等待你退出… 剩余 {1} 秒" -f $main.Count, $left) -ForegroundColor DarkGray
        }

        Start-Sleep -Milliseconds 500
        $elapsed += 0.5
    }
}

function Request-CodexExit {
    param([int]$Seconds = 120)

    $main = @(Get-CodexMainProcesses)
    if ($main.Count -eq 0) {
        Write-Ok 'Codex 当前没有运行'
        return
    }

    Write-Warn2 "Codex 正在运行（$($main.Count) 个进程）"
    Write-Host '      本脚本不会强制结束 Codex，请手动完全退出：' -ForegroundColor Yellow
    Write-Host '        · 关闭主窗口' -ForegroundColor DarkGray
    Write-Host '        · 右键右下角托盘图标，选择退出' -ForegroundColor DarkGray
    Write-Host '        · 如果装了 CC Switch，也请一并退出（否则它会自动拉起 Codex）' -ForegroundColor DarkGray
    Write-Host "      退出后脚本会自动继续，最多等 $Seconds 秒。" -ForegroundColor Yellow

    if (Wait-CodexExited -Seconds $Seconds) {
        Write-Ok '已确认 Codex 完全退出'
    } else {
        throw "等了 $Seconds 秒，Codex 仍未退出。请手动退出后重试，或用 -QuitTimeout 加长等待。"
    }
}

function Find-FreePort {
    param([int[]]$Candidates)
    foreach ($candidate in $Candidates) {
        $listener = $null
        try {
            $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $candidate)
            $listener.Start()
            $listener.Stop()
            return $candidate
        } catch {
            if ($listener) { try { $listener.Stop() } catch { } }
        }
    }
    return 0
}

function Get-TargetList {
    param([int]$DebugPort)
    $raw = Invoke-RestMethod -Uri "http://127.0.0.1:$DebugPort/json/list" -TimeoutSec 4 -UseBasicParsing
    return @($raw)
}

function Select-CodexTarget {
    param([object[]]$Targets)
    $pages = @($Targets | Where-Object { $_.type -eq 'page' -and $_.webSocketDebuggerUrl })
    if ($pages.Count -eq 0) { return $null }

    $app = @($pages | Where-Object { $_.url -match '^app://' })
    if ($app.Count -gt 0) { return $app[0] }

    $idx = @($pages | Where-Object { $_.url -match 'index\.html' })
    if ($idx.Count -gt 0) { return $idx[0] }

    return $pages[0]
}

function Connect-CodexPage {
    param([int]$DebugPort, [int]$TimeoutMs = 15000)
    $targets = Get-TargetList -DebugPort $DebugPort
    $target = Select-CodexTarget -Targets $targets
    if (-not $target) { throw '没有找到 Codex 页面调试目标。' }
    [CodexZh.Cdp]::Connect($target.webSocketDebuggerUrl, $TimeoutMs)
    return $target
}

function Invoke-PageEval {
    param(
        [string]$Expression,
        [int]$TimeoutMs = 20000
    )

    $raw = [CodexZh.Cdp]::Eval($Expression, $TimeoutMs)
    $obj = $raw | ConvertFrom-Json

    if ($obj.PSObject.Properties.Name -contains 'error') {
        throw "CDP 返回错误: $($obj.error.message)"
    }

    $result = $obj.result
    if ($result.PSObject.Properties.Name -contains 'exceptionDetails') {
        $detail = $result.exceptionDetails
        $msg = $detail.text
        if ($detail.exception -and $detail.exception.description) {
            $msg = "$msg :: $($detail.exception.description)"
        }
        throw "页面内脚本异常: $msg"
    }

    return $result.result.value
}

function Wait-StatsigReady {
    param([int]$Seconds = 25)

    $probe = @'
(function(){
  try{
    var S = window.__STATSIG__;
    if(!S) return false;
    var c = S.firstInstance || (S.instances && S.instances[0]);
    return !!(c && c.loadingStatus === 'Ready');
  }catch(e){ return false; }
})()
'@

    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        try {
            if (Invoke-PageEval -Expression $probe -TimeoutMs 8000) { return $true }
        } catch { }
        Start-Sleep -Milliseconds 600
    }
    return $false
}

# ------------------------------------------------------------ 页面内脚本 ----
# MODE = read  : 只统计当前 enable_i18n 的值
# MODE = patch : 写入 enable_i18n = true

$PageScript = @'
(function(){
  var MODE = '__MODE__';
  var PREFIX = '__PREFIX__';
  var LAYER = '__LAYER__';
  var LAYER_HASH = '__LAYER_HASH__';
  var CURRENT_KEY_ONLY = __CURRENT_KEY_ONLY__;

  var report = {
    mode: MODE,
    currentKey: null,
    currentKeyFound: false,
    enableI18n: null,
    localeSource: null,
    keys: [],
    actions: [],
    ok: false,
    note: ''
  };

  function isArray(v){ return Object.prototype.toString.call(v) === '[object Array]'; }

  function getKeyList(){
    var out = [];
    try{
      for (var i = 0; i < localStorage.length; i++){
        var k = localStorage.key(i);
        if (k && k.indexOf(PREFIX) === 0) out.push(k);
      }
    }catch(e){}
    return out;
  }

  var client = null;
  try{
    var S = window.__STATSIG__;
    if (S) client = S.firstInstance || (S.instances && S.instances[0]) || null;
  }catch(e){}

  var currentKey = null;
  if (client){
    try{
      var ctx = client.getContext();
      var ad = client.dataAdapter || client._dataAdapter;
      if (ad && ad._getCacheKey){
        var k = ad._getCacheKey(ctx.user);
        if (k != null){
          currentKey = String(k);
          if (currentKey.indexOf(PREFIX) !== 0) currentKey = PREFIX + currentKey;
        }
      }
    }catch(e){ report.note += 'key:' + e.message + ';'; }
  }

  var keys = getKeyList();

  if (!currentKey && keys.length){
    var best = null, bestTs = -1;
    for (var i = 0; i < keys.length; i++){
      try{
        var w = JSON.parse(localStorage.getItem(keys[i]) || '{}');
        var ts = Number(w && w.receivedAt) || 0;
        if (ts > bestTs){ bestTs = ts; best = keys[i]; }
      }catch(e){}
    }
    if (best){ currentKey = best; report.note += 'fallback:newest;'; }
  }

  function isTarget(n){
    var s = String(n);
    return s === LAYER || s === LAYER_HASH;
  }

  function handlePayload(payload){
    var res = { found: false, enableI18n: null, localeSource: null, changed: false, inserted: false };
    if (!payload || typeof payload !== 'object') return res;

    var lc = payload.layer_configs;

    function resolve(node){
      if (!node || typeof node !== 'object') return null;
      if (node.v != null && payload.values && payload.values[String(node.v)]
          && typeof payload.values[String(node.v)] === 'object'){
        return payload.values[String(node.v)];
      }
      if (node.value && typeof node.value === 'object') return node.value;
      if (node.__value && typeof node.__value === 'object') return node.__value;
      return node;
    }

    var candidates = [];
    if (isArray(lc)){
      for (var i = 0; i < lc.length; i++){
        var it = lc[i];
        if (!it) continue;
        if (isTarget(it.name) || isTarget(it.id)) candidates.push(it);
      }
    } else if (lc && typeof lc === 'object'){
      for (var key in lc){
        if (!Object.prototype.hasOwnProperty.call(lc, key)) continue;
        if (isTarget(key)) candidates.push(lc[key]);
      }
    }

    if (candidates.length){
      res.found = true;
      for (var c = 0; c < candidates.length; c++){
        var t = resolve(candidates[c]);
        if (!t) continue;
        if (res.enableI18n === null && typeof t.enable_i18n !== 'undefined') res.enableI18n = t.enable_i18n;
        if (res.localeSource === null && typeof t.locale_source !== 'undefined') res.localeSource = t.locale_source;
        if (MODE !== 'read'){
          if (t.enable_i18n !== true){ t.enable_i18n = true; res.changed = true; }
          if (!Object.prototype.hasOwnProperty.call(t, 'locale_source')){
            t.locale_source = 'SYSTEM';
            res.changed = true;
          }
        }
      }
      if (MODE !== 'read'){ res.enableI18n = true; }
      return res;
    }

    if (MODE === 'read') return res;

    if (!lc || typeof lc !== 'object' || isArray(lc)){
      payload.layer_configs = {};
      lc = payload.layer_configs;
    }
    if (!payload.values || typeof payload.values !== 'object' || isArray(payload.values)){
      payload.values = {};
    }

    var maxIdx = -1;
    for (var vk in payload.values){
      if (!Object.prototype.hasOwnProperty.call(payload.values, vk)) continue;
      var n = parseInt(vk, 10);
      if (!isNaN(n) && n > maxIdx) maxIdx = n;
    }

    var idx = String(maxIdx + 1);
    payload.values[idx] = { enable_i18n: true, locale_source: 'SYSTEM' };
    lc[LAYER] = { v: idx, r: 'codex-zh-local', s: [], is_device_based: true };
    if (!payload.response_format) payload.response_format = 'init-v2';

    res.found = true;
    res.enableI18n = true;
    res.localeSource = 'SYSTEM';
    res.changed = true;
    res.inserted = true;
    return res;
  }

  function handleKey(key){
    var out = { key: key, result: 'unknown', enableI18n: null };
    var raw;
    try{ raw = localStorage.getItem(key); }catch(e){ out.result = 'read-error'; return out; }
    if (raw == null){ out.result = 'missing'; return out; }

    var w;
    try{ w = JSON.parse(raw); }catch(e){ out.result = 'bad-json'; return out; }
    if (!w || typeof w !== 'object'){ out.result = 'bad-wrapper'; return out; }

    var isStr = typeof w.data === 'string';
    var p;
    try{ p = isStr ? JSON.parse(w.data) : w.data; }catch(e){ out.result = 'bad-payload'; return out; }

    var r = handlePayload(p);
    out.enableI18n = r.enableI18n;

    if (!r.found){ out.result = 'layer-missing'; return out; }

    if (MODE === 'read'){
      out.result = 'present';
      return out;
    }

    if (!r.changed){
      out.result = 'already-true';
      return out;
    }

    w.source = w.source || 'Bootstrap';
    w.data = isStr ? JSON.stringify(p) : p;
    w.receivedAt = Date.now();

    try{ localStorage.setItem(key, JSON.stringify(w)); }
    catch(e){ out.result = 'write-error'; return out; }

    out.result = r.inserted ? 'inserted' : 'patched';
    return out;
  }

  report.keys = keys;
  report.currentKey = currentKey;

  if (MODE !== 'read' && currentKey && keys.indexOf(currentKey) === -1){
    var seed = {
      response_format: 'init-v2',
      feature_gates: {},
      dynamic_configs: {},
      layer_configs: {},
      values: {},
      has_updates: true,
      time: Date.now(),
      hash_used: 'none'
    };
    handlePayload(seed);
    var wrapper = {
      source: 'Bootstrap',
      data: JSON.stringify(seed),
      receivedAt: Date.now(),
      stableID: null,
      fullUserHash: null
    };
    try{
      localStorage.setItem(currentKey, JSON.stringify(wrapper));
      report.actions.push({ key: currentKey, result: 'created', enableI18n: true });
      report.enableI18n = true;
      report.currentKeyFound = true;
      report.ok = true;
    }catch(e){
      report.actions.push({ key: currentKey, result: 'create-error', enableI18n: null });
    }
    keys = getKeyList();
    report.keys = keys;
  }

  var order = [];
  if (currentKey && keys.indexOf(currentKey) !== -1) order.push(currentKey);
  if (!CURRENT_KEY_ONLY) {
    for (var j = 0; j < keys.length; j++){ if (keys[j] !== currentKey) order.push(keys[j]); }
  }

  for (var q = 0; q < order.length; q++){
    var item = handleKey(order[q]);
    report.actions.push(item);
    if (order[q] === currentKey){
      report.enableI18n = (typeof item.enableI18n === 'undefined' ? null : item.enableI18n);
    }
    if (item.result === 'patched' || item.result === 'inserted' || item.result === 'already-true') report.ok = true;
  }

  report.currentKeyFound = !!(currentKey && report.keys.indexOf(currentKey) !== -1);

  if (MODE === 'read'){ report.ok = (report.enableI18n === true); }

  return JSON.stringify(report);
})()
'@

function New-PageExpression {
    param([string]$Mode)
    $onlyCurrent = if ($CurrentKeyOnly) { 'true' } else { 'false' }
    return $PageScript.
        Replace('__MODE__', $Mode).
        Replace('__PREFIX__', $CachePrefix).
        Replace('__LAYER__', $Layer).
        Replace('__LAYER_HASH__', $LayerHash).
        Replace('__CURRENT_KEY_ONLY__', $onlyCurrent)
}

function Invoke-PageReport {
    param([string]$Mode, [int]$TimeoutMs = 30000)
    $expr = New-PageExpression -Mode $Mode
    $text = Invoke-PageEval -Expression $expr -TimeoutMs $TimeoutMs
    if (-not $text) { throw '页面没有返回结果。' }
    return ($text | ConvertFrom-Json)
}

function Show-Report {
    param($Report, [string]$Title)

    Write-Host ''
    Write-Host "  --- $Title ---" -ForegroundColor DarkGray
    Write-Host ("  当前缓存键 : {0}" -f $(if ($Report.currentKey) { $Report.currentKey } else { '(未取到)' }))
    Write-Host ("   已存在    : {0}" -f $(if ($Report.currentKeyFound) { '是' } else { '否' }))
    Write-Host ("   enable_i18n: {0}" -f $(if ($null -eq $Report.enableI18n) { '(未找到 Layer)' } else { $Report.enableI18n }))
    Write-Host ("   缓存键总数 : {0}" -f (@($Report.keys).Count))

    foreach ($a in @($Report.actions)) {
        $short = $a.key
        if ($short.Length -gt 46) { $short = $short.Substring(0, 20) + '...' + $short.Substring($short.Length - 20) }
        Write-Host ("   - {0}  =>  {1}" -f $short, $a.result) -ForegroundColor DarkGray
    }

    if ($Report.note) { Write-Host "   备注: $($Report.note)" -ForegroundColor DarkGray }
}

# ------------------------------------------------------------------ 主流程 ----

Write-Host ''
Write-Host '====================================================' -ForegroundColor DarkGray
Write-Host ' Codex 桌面版 中文界面修复' -ForegroundColor White
Write-Host '====================================================' -ForegroundColor DarkGray

# 1) 定位包
Write-Step '定位 Codex 桌面包'

try {
    $package = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction Stop |
        Sort-Object Version -Descending | Select-Object -First 1
} catch {
    $package = $null
}

if (-not $package) {
    Write-Fail '没找到 OpenAI.Codex 这个 MSIX 包。'
    Write-Host '  本脚本只支持 Microsoft Store / MSIX 安装的 Codex 桌面版。' -ForegroundColor Yellow
    exit 1
}

$manifestPath = Join-Path $package.InstallLocation 'AppxManifest.xml'
if (-not (Test-Path -LiteralPath $manifestPath)) {
    Write-Fail "包清单不存在: $manifestPath"
    exit 1
}

[xml]$manifest = Get-Content -Raw -LiteralPath $manifestPath
$applications = @($manifest.Package.Applications.Application)
$entry = @($applications | Where-Object { $_.Id -eq 'App' })[0]
if (-not $entry) { $entry = $applications[0] }

$Aumid = "$($package.PackageFamilyName)!$($entry.Id)"

Write-Ok "版本 $($package.Version)"
Write-Ok "AUMID $Aumid"

if ($SelfTest) {
    Write-Step '自检完成'
    Write-Ok '内嵌 C# 编译通过'
    Write-Ok '未启动 Codex，可以正常运行脚本了'
    exit 0
}

# 2) 防呆：不要在 Codex 内置终端里跑
$ancestors = Get-AncestorNames
$badParent = @($ancestors | Where-Object { $_ -match $ProcessPattern })
if ($badParent.Count -gt 0) {
    Write-Fail "检测到当前终端运行在 $($badParent[0]) 里。"
    Write-Host '  脚本结束时会重启 Codex，在这里跑会把这个终端一起关掉。' -ForegroundColor Yellow
    Write-Host '  请从开始菜单单独打开 PowerShell 再运行。' -ForegroundColor Yellow
    exit 1
}

# 3) 检查运行状态，能复用就复用
Write-Step '检查 Codex 运行状态'

$ReusePort = 0
$mainProcesses = @(Get-CodexMainProcesses)

if ($mainProcesses.Count -eq 0) {
    Write-Ok 'Codex 当前没有运行'
} else {
    Write-Warn2 "Codex 正在运行（$($mainProcesses.Count) 个进程）"
    foreach ($proc in $mainProcesses) {
        $candidate = Get-DebugPortFromProcess -Process $proc
        if ($candidate -gt 0 -and (Test-CdpEndpoint -DebugPort $candidate)) {
            $ReusePort = $candidate
            break
        }
    }
    if ($ReusePort -gt 0) {
        Write-Ok "检测到可用的调试端口 $ReusePort，直接复用，不重启 Codex"
    } else {
        Write-Warn2 '没有可复用的调试端口'
    }
}

# 4) 定端口
Write-Step '准备调试端口'

if ($ReusePort -gt 0) {
    $DebugPort = $ReusePort
    Write-Ok "使用已有端口 $DebugPort"
} else {
    $candidates = @()
    if ($Port -gt 0) { $candidates += $Port } else { $candidates += 9230..9270 }

    $DebugPort = Find-FreePort -Candidates $candidates
    if ($DebugPort -eq 0) {
        Write-Fail '没有可用端口。'
        exit 1
    }
    Write-Ok "使用端口 $DebugPort"
}

# 5) 需要启动时，请用户自己退出 Codex
$NeedLaunch = ($ReusePort -eq 0)

if (-not $NeedLaunch) {
    Write-Step '复用已有实例，跳过退出与启动'
} elseif ($Inspect) {
    Write-Step '只读模式需要一个已开启调试端口的实例'
    Write-Fail '当前 Codex 没有可用的调试端口。'
    Write-Host '  -Inspect 不会重启 Codex。请先手动带调试端口启动它，或去掉 -Inspect 直接运行。' -ForegroundColor Yellow
    exit 1
} elseif ($SkipProcessStop) {
    Write-Step '按要求跳过退出等待'
    Write-Warn2 '如果 Codex 仍开着且没带调试端口，稍后多半会连不上'
} else {
    Write-Step '请手动退出 Codex（脚本不会强制结束进程）'
    try {
        Request-CodexExit -Seconds $QuitTimeout
    } catch {
        Write-Fail $_.Exception.Message
        exit 1
    }
}

# 6) 启动
if (-not $NeedLaunch) {
    Write-Host ''
    Write-Host '  正在使用你已启动的实例，不做任何重启。' -ForegroundColor DarkGray
} else {
    Write-Step '以调试模式启动 Codex'

    $launchArgs = "--remote-debugging-port=$DebugPort --remote-allow-origins=http://127.0.0.1:$DebugPort"
    try {
        $newPid = [CodexZh.Launcher]::Activate($Aumid, $launchArgs)
        Write-Ok "已发起启动，PID $newPid"
    } catch {
        Write-Fail "启动失败: $($_.Exception.Message)"
        Write-Host '  可以直接在开始菜单打开 Codex，然后手动加调试端口重试。' -ForegroundColor Yellow
        exit 1
    }
}

# 7) 等页面
Write-Step '等待调试端口就绪'

$waitSeconds = if ($Inspect) { 12 } else { $TimeoutSeconds }
$deadline = (Get-Date).AddSeconds($waitSeconds)
$target = $null

while ((Get-Date) -lt $deadline) {
    try {
        $list = Get-TargetList -DebugPort $DebugPort
        $target = Select-CodexTarget -Targets $list
    } catch {
        $target = $null
    }
    if ($target) { break }
    Start-Sleep -Milliseconds 500
}

if (-not $target) {
    Write-Fail "等了 $waitSeconds 秒还是没拿到调试目标。"
    if ($Inspect) {
        Write-Host '  只读模式要求 Codex 已经带着 --remote-debugging-port 在跑。' -ForegroundColor Yellow
        Write-Host '  去掉 -Inspect 直接运行即可，脚本会自己带端口启动。' -ForegroundColor Yellow
    } else {
        Write-Host "  可以手动访问 http://127.0.0.1:$DebugPort/json/list 看看是否有内容。" -ForegroundColor Yellow
    }
    exit 1
}

Write-Ok "页面: $($target.url)"

try {
    [CodexZh.Cdp]::Connect($target.webSocketDebuggerUrl, 15000)
} catch {
    Write-Fail "连接调试通道失败: $($_.Exception.Message)"
    exit 1
}

Write-Ok '调试通道已连接'

# 8) 等 Statsig
Write-Step '等待 Statsig 客户端进入 Ready'

if (Wait-StatsigReady -Seconds ([Math]::Min(30, $TimeoutSeconds))) {
    Write-Ok 'Statsig 已就绪'
} else {
    Write-Warn2 '没等到 Ready，继续尝试（缓存可能已经存在）'
}

# 9) 读 / 写
if ($Inspect) {
    Write-Step '读取当前缓存状态'
    $report = Invoke-PageReport -Mode 'read'
    Show-Report -Report $report -Title '当前状态'
    Write-Host ''
    Write-Host '  只读模式结束，未写入任何内容。' -ForegroundColor Yellow
    [CodexZh.Cdp]::Close()
    exit 0
}

Write-Step '写入中文开关（第 1 遍）'

$first = Invoke-PageReport -Mode 'patch'
Show-Report -Report $first -Title '第 1 遍写入'

if (-not $first.ok) {
    Write-Warn2 '第 1 遍没有改动成功，刷新后再试一次'
}

# 10) 刷新页面，让新缓存生效
Write-Step '刷新 Codex 页面'

try {
    [void](Invoke-PageEval -Expression 'location.reload(); "reloading"' -TimeoutMs 8000)
} catch { }
Start-Sleep -Seconds 4

try {
    [CodexZh.Cdp]::Close()
} catch { }

$reconnected = $false
$deadline = (Get-Date).AddSeconds(20)
while ((Get-Date) -lt $deadline) {
    try {
        Connect-CodexPage -DebugPort $DebugPort | Out-Null
        $reconnected = $true
        break
    } catch {
        Start-Sleep -Milliseconds 800
    }
}

if (-not $reconnected) {
    Write-Fail '刷新后无法重新连接调试通道。'
    exit 1
}

Write-Ok '已重新连接'

[void](Wait-StatsigReady -Seconds ([Math]::Min(25, $TimeoutSeconds)))

# 11) 复查；如果被覆盖就再写一遍
Write-Step '复查 enable_i18n 是否保持'

$check = Invoke-PageReport -Mode 'read'
Show-Report -Report $check -Title '刷新后状态'

if ($check.enableI18n -ne $true) {
    Write-Warn2 '刷新后被覆盖了，再写一遍'
    $second = Invoke-PageReport -Mode 'patch'
    Show-Report -Report $second -Title '第 2 遍写入'
    $check = Invoke-PageReport -Mode 'read'
    Show-Report -Report $check -Title '最终状态'
}

if ($check.enableI18n -eq $true) {
    Write-Ok 'enable_i18n 已经是 true'
} else {
    Write-Fail 'enable_i18n 仍未生效'
    Write-Host '  可能原因：Layer 名称变了，或当前 Codex 版本改了缓存结构。' -ForegroundColor Yellow
    Write-Host '  可用 -Inspect 查看实际结构，或换 -Layer 参数重试。' -ForegroundColor Yellow
}

# 12) 收尾
[CodexZh.Cdp]::Close()

if ($KeepDebugInstance) {
    Write-Step '按要求保留当前实例'
    Write-Host ''
    Write-Host '  现在看一眼 Codex 界面是不是中文了。' -ForegroundColor Green
    Write-Host "  注意：当前实例带调试端口 $DebugPort，用完正常关闭即可。" -ForegroundColor DarkGray
} elseif (-not $NeedLaunch) {
    Write-Step '复用模式：不关闭也不重启'
    Write-Host ''
    Write-Host '  这个实例是你自己启动的，脚本不会去关它。' -ForegroundColor Yellow
    Write-Host '  要让中文生效，请完全退出 Codex 后重新打开。' -ForegroundColor Yellow
} else {
    Write-Step '正常重启 Codex'

    try {
        [CodexZh.Cdp]::Connect($target.webSocketDebuggerUrl, 5000)
        [void][CodexZh.Cdp]::Call('Browser.close', '{}', 5000)
        Write-Ok '已发送优雅关闭请求'
    } catch {
        Write-Warn2 '优雅关闭请求未送达'
    } finally {
        [CodexZh.Cdp]::Close()
    }

    $exited = Wait-CodexExited -Seconds 20 -Quiet
    if (-not $exited) {
        Write-Warn2 'Codex 没有自行退出，请手动完全退出'
        $exited = Wait-CodexExited -Seconds $QuitTimeout
    }

    if ($exited) {
        Start-Sleep -Seconds 2
        [void][CodexZh.Launcher]::Activate($Aumid, '')
        Write-Ok 'Codex 已重新打开'
    } else {
        Write-Warn2 '未能确认 Codex 退出，已跳过自动重启，请手动打开'
    }
}

Write-Host ''
Write-Host '====================================================' -ForegroundColor DarkGray
if ($check.enableI18n -eq $true) {
    Write-Host ' 完成：中文缓存已写入' -ForegroundColor Green
    Write-Host ' 如果界面还是英文，重跑一次；仍然不行请重装 Codex 后再试。' -ForegroundColor DarkGray
} else {
    Write-Host ' 未完成：请把上面的输出发给我排查' -ForegroundColor Red
}
Write-Host ' 说明：只翻译桌面 UI，聊天正文和代码输出不在翻译范围内。' -ForegroundColor DarkGray
Write-Host '====================================================' -ForegroundColor DarkGray
Write-Host ''
