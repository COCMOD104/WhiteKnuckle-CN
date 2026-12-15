param(
    [int]$Port = 3488,
    [switch]$CliUpdateOnly
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.Web.Extensions

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RootDir   = Split-Path -Parent $ScriptDir
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$StateFile = Join-Path $RootDir "local_state.json"

function Read-JsonFile($path) {
    if (-not (Test-Path $path)) { return $null }
    $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    return ($raw | ConvertFrom-Json)
}

function Write-JsonFile($path, $obj) {
    $parent = Split-Path -Parent $path
    if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    $json = $obj | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($path, $json, $Utf8NoBom)
}

function Get-FileSha256($path) {
    return (Get-FileHash -Path $path -Algorithm SHA256).Hash.ToUpper()
}

function Find-GameDir {
    # 1. Check saved override first
    $st = Read-JsonFile $StateFile
    if ($st -and $st.gameDir -and (Test-Path (Join-Path $st.gameDir "White Knuckle.exe"))) {
        return $st.gameDir
    }
    # 2. Check Steam registry + libraryfolders.vdf
    try {
        $steamPath = (Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
        if ($steamPath) {
            $steamPath = $steamPath -replace '/', '\'
            $cands = @($steamPath)
            $vdf = Join-Path $steamPath 'steamapps\libraryfolders.vdf'
            if (Test-Path $vdf) {
                $content = [System.IO.File]::ReadAllText($vdf, [System.Text.Encoding]::UTF8)
                $matches = [regex]::Matches($content, '"path"\s+"([^"]+)"')
                foreach ($m in $matches) {
                    $cands += ($m.Groups[1].Value -replace '\\\\', '\')
                }
            }
            foreach ($lib in ($cands | Select-Object -Unique)) {
                $tryDir = Join-Path $lib 'steamapps\common\White Knuckle'
                if (Test-Path (Join-Path $tryDir 'White Knuckle.exe')) {
                    return $tryDir
                }
            }
        }
    } catch {}
    # 3. Common drive fallback
    foreach ($drv in @('C','D','E','F','G')) {
        foreach ($sub in @('SteamLibrary\steamapps\common\White Knuckle', 'Program Files (x86)\Steam\steamapps\common\White Knuckle', 'Steam\steamapps\common\White Knuckle')) {
            $tryDir = "${drv}:\$sub"
            if (Test-Path (Join-Path $tryDir 'White Knuckle.exe')) { return $tryDir }
        }
    }
    return ""
}

function Get-UpdateConfig {
    $cfg = Read-JsonFile (Join-Path $RootDir "update_source.json")
    return $cfg
}

function Is-RemoteConfigured($cfg) {
    if (-not $cfg -or -not $cfg.repo) { return $false }
    if ($cfg.repo -match 'YOUR_GITHUB_USER') { return $false }
    return $true
}

$script:ResolvedRef = $null
$script:RefAttempted = $false
$script:WorkingMirrorTpl = $null

function Get-LatestRef($cfg) {
    if ($script:ResolvedRef) { return $script:ResolvedRef }
    if ($script:RefAttempted) { return $cfg.branch }
    $script:RefAttempted = $true
    try {
        $apiUrl = "https://api.github.com/repos/$($cfg.repo)/commits/$($cfg.branch)"
        $req = [System.Net.HttpWebRequest]::Create($apiUrl)
        $req.UserAgent = "WhiteKnuckleCN-Manager/1.0"
        $req.Timeout = 3000
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $obj = ($sr.ReadToEnd()) | ConvertFrom-Json
        $resp.Close()
        if ($obj -and $obj.sha) {
            $script:ResolvedRef = $obj.sha
            return $script:ResolvedRef
        }
    } catch {}
    return $cfg.branch
}

function Fetch-RemoteBytes($relPath) {
    $cfg = Get-UpdateConfig
    if (-not (Is-RemoteConfigured $cfg)) { return $null }
    $ref = Get-LatestRef $cfg
    $ordered = @()
    if ($script:WorkingMirrorTpl) { $ordered += $script:WorkingMirrorTpl }
    foreach ($m in $cfg.mirrors) {
        if ($m -ne $script:WorkingMirrorTpl) { $ordered += $m }
    }
    foreach ($tpl in $ordered) {
        $url = $tpl.Replace("{repo}", $cfg.repo).Replace("{branch}", $ref).Replace("{path}", $relPath)
        try {
            $req = [System.Net.HttpWebRequest]::Create($url)
            $req.UserAgent = "WhiteKnuckleCN-Manager/1.0"
            $req.Timeout = 6000
            $req.ReadWriteTimeout = 10000
            $resp = $req.GetResponse()
            $ms = New-Object System.IO.MemoryStream
            $resp.GetResponseStream().CopyTo($ms)
            $resp.Close()
            $script:WorkingMirrorTpl = $tpl
            return @{ bytes = $ms.ToArray(); url = $url }
        } catch {
            if ($tpl -eq $script:WorkingMirrorTpl) { $script:WorkingMirrorTpl = $null }
            continue
        }
    }
    return $null
}

function Get-StatusObj {
    $gameDir = Find-GameDir
    $running = [bool](Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue)
    $localManifest = Read-JsonFile (Join-Path $RootDir "manifest.json")
    $cfg = Get-UpdateConfig

    $bepInstalled = $false
    $cnInstalled  = $false
    $cnVersion    = "未安装"
    $mpInstalled  = $false
    $mpVersion    = "未安装"
    $fontMode     = "默认系统等线 (Deng.ttf)"
    $conflicts    = @()

    if ($gameDir -and (Test-Path $gameDir)) {
        $bepInstalled = (Test-Path (Join-Path $gameDir "winhttp.dll")) -and (Test-Path (Join-Path $gameDir "BepInEx\core\BepInEx.dll"))
        $cnDir = Join-Path $gameDir "BepInEx\plugins\WhiteKnuckleCN"
        if (Test-Path (Join-Path $cnDir "WhiteKnuckleCN.dll")) {
            $cnInstalled = $true
            $verFile = Read-JsonFile (Join-Path $cnDir "version.json")
            if ($verFile -and $verFile.version) {
                $cnVersion = $verFile.version
            } else {
                $cnVersion = "已安装 (未知小版本)"
            }
            if (Test-Path (Join-Path $cnDir "font.ttf")) {
                $fontMode = "自定义字体 (font.ttf)"
            }
        }
        $mpDirs = Get-ChildItem (Join-Path $gameDir "BepInEx\plugins") -Recurse -Filter "WKMultiPlayerMod.dll" -ErrorAction SilentlyContinue
        if ($mpDirs) {
            $mpInstalled = $true
            $mpFolder = Split-Path -Parent $mpDirs[0].FullName
            $mjson = Read-JsonFile (Join-Path $mpFolder "manifest.json")
            $mpVersion = if ($mjson -and $mjson.version_number) { $mjson.version_number } else { "已安装" }
        }
        # Detect conflicts
        foreach ($c in @("version.dll", "MelonLoader", "Mods", "UserData", "UserLibs", "AutoTranslator")) {
            if (Test-Path (Join-Path $gameDir $c)) { $conflicts += $c }
        }
        if (Test-Path (Join-Path $gameDir "BepInEx\plugins\XUnity.AutoTranslator")) {
            $conflicts += "BepInEx\plugins\XUnity.AutoTranslator"
        }
    }

    return @{
        gameDir          = $gameDir
        gameFound        = [bool]($gameDir -and (Test-Path (Join-Path $gameDir "White Knuckle.exe")))
        gameRunning      = $running
        bepInstalled     = $bepInstalled
        cnInstalled      = $cnInstalled
        cnVersion        = $cnVersion
        mpInstalled      = $mpInstalled
        mpVersion        = $mpVersion
        fontMode         = $fontMode
        conflicts        = $conflicts
        bundledVersion   = if ($localManifest) { $localManifest.version } else { "1.0.3" }
        bundledChangelog = if ($localManifest) { $localManifest.changelog } else { @() }
        bundledHistory   = if ($localManifest -and $localManifest.history) { $localManifest.history } else { @() }
        remoteConfigured = (Is-RemoteConfigured $cfg)
        remoteRepo       = if ($cfg) { $cfg.repo } else { "" }
    }
}

function Invoke-CheckUpdate {
    $cfg = Get-UpdateConfig
    $localManifest = Read-JsonFile (Join-Path $RootDir "manifest.json")
    $st = Get-StatusObj
    if (-not (Is-RemoteConfigured $cfg)) {
        return @{
            ok        = $true
            source    = "local"
            latest    = $localManifest.version
            current   = $st.cnVersion
            hasUpdate = ($st.cnVersion -ne $localManifest.version)
            updatedAt = $localManifest.updatedAt
            changelog = $localManifest.changelog
            history   = if ($localManifest.history) { $localManifest.history } else { @() }
            message   = "尚未配置 GitHub 远端仓库，当前对比本地内置包 v$($localManifest.version)。"
        }
    }
    $res = Fetch-RemoteBytes "manifest.json"
    if (-not $res) {
        return @{
            ok        = $false
            source    = "remote_error"
            latest    = $localManifest.version
            current   = $st.cnVersion
            hasUpdate = $false
            changelog = @()
            history   = if ($localManifest -and $localManifest.history) { $localManifest.history } else { @() }
            message   = "无法连接 GitHub 及国内镜像线路，可先使用本地离线更新。"
        }
    }
    $remoteText = [System.Text.Encoding]::UTF8.GetString($res.bytes)
    $remote = $remoteText | ConvertFrom-Json
    return @{
        ok        = $true
        source    = "remote"
        mirrorUrl = $res.url
        latest    = $remote.version
        current   = $st.cnVersion
        hasUpdate = ($st.cnVersion -ne $remote.version)
        updatedAt = $remote.updatedAt
        changelog = $remote.changelog
        history   = if ($remote.history) { $remote.history } else { @() }
        message   = if ($st.cnVersion -ne $remote.version) { "发现新版 v$($remote.version)（$($remote.updatedAt)）" } else { "当前已是最新版本 v$($remote.version)" }
    }
}

function Ensure-BepInEx($gameDir) {
    $bepCore = Join-Path $gameDir "BepInEx\core\BepInEx.dll"
    $winhttp = Join-Path $gameDir "winhttp.dll"
    if ((Test-Path $bepCore) -and (Test-Path $winhttp)) { return "BepInEx 已就绪" }
    $localBase = Join-Path $RootDir "payload\bepinex_base"
    if (Test-Path $localBase) {
        Copy-Item -Path "$localBase\*" -Destination $gameDir -Recurse -Force
        return "已自动安装内置 BepInEx 5.4.23.6"
    }
    # Download BepInEx if missing locally
    $tmpZip = Join-Path $env:TEMP "BepInEx_wk.zip"
    $urls = @(
        "https://ghfast.top/https://github.com/BepInEx/BepInEx/releases/download/v5.4.23.6/BepInEx_win_x64_5.4.23.6.zip",
        "https://gh-proxy.com/https://github.com/BepInEx/BepInEx/releases/download/v5.4.23.6/BepInEx_win_x64_5.4.23.6.zip",
        "https://github.com/BepInEx/BepInEx/releases/download/v5.4.23.6/BepInEx_win_x64_5.4.23.6.zip"
    )
    $ok = $false
    foreach ($u in $urls) {
        try { Invoke-WebRequest -Uri $u -OutFile $tmpZip -UseBasicParsing -TimeoutSec 25; $ok = $true; break } catch {}
    }
    if (-not $ok) { throw "未找到本地 BepInEx 底座且在线下载失败" }
    Expand-Archive -Path $tmpZip -DestinationPath $gameDir -Force
    Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue
    return "已在线安装 BepInEx 5.4.23.6"
}

function Invoke-InstallOrUpdateCN([bool]$preferRemote) {
    $gameDir = Find-GameDir
    if (-not $gameDir -or -not (Test-Path (Join-Path $gameDir "White Knuckle.exe"))) {
        return @{ ok = $false; message = "未检测到 White Knuckle 游戏目录，请先在页面上方指定游戏路径。" }
    }
    if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
        return @{ ok = $false; message = "检测到游戏正在运行，请先完全退出 White Knuckle 再点更新（避免 DLL 文件被占用）。" }
    }

    $logs = @()
    $logs += (Ensure-BepInEx $gameDir)

    $cfg = Get-UpdateConfig
    $useRemote = $preferRemote -and (Is-RemoteConfigured $cfg)
    $manifest = $null
    $usedSource = "本地内置包"

    if ($useRemote) {
        $script:ResolvedRef = $null
        $script:RefAttempted = $false
        $mRes = Fetch-RemoteBytes "manifest.json"
        if ($mRes) {
            $manifest = ([System.Text.Encoding]::UTF8.GetString($mRes.bytes)) | ConvertFrom-Json
            $usedSource = "云端仓库 ($($cfg.repo))"
        } else {
            $logs += "云端线路不可达，自动回退到本地内置包。"
            $useRemote = $false
        }
    }
    if (-not $manifest) {
        $manifest = Read-JsonFile (Join-Path $RootDir "manifest.json")
    }

    $targetDir = Join-Path $gameDir "BepInEx\plugins\WhiteKnuckleCN"
    New-Item -ItemType Directory -Force -Path $targetDir | Out-Null

    foreach ($f in $manifest.files) {
        $destFile = Join-Path $targetDir $f.name
        if ($useRemote) {
            $fRes = Fetch-RemoteBytes $f.path
            if (-not $fRes) { throw "下载 $($f.name) 失败，已中止更新。" }
            $tmp = "$destFile.tmp"
            [System.IO.File]::WriteAllBytes($tmp, $fRes.bytes)
            $hash = Get-FileSha256 $tmp
            if ($f.sha256 -and $hash -ne $f.sha256.ToUpper()) {
                Remove-Item $tmp -Force -ErrorAction SilentlyContinue
                throw "$($f.name) SHA-256 校验不匹配，已拦截写入！"
            }
            Move-Item $tmp $destFile -Force
        } else {
            $srcFile = Join-Path $RootDir ($f.path -replace '/', '\')
            if (-not (Test-Path $srcFile)) { throw "缺少本地文件：$srcFile" }
            Copy-Item $srcFile $destFile -Force
        }
        $logs += "已更新 $($f.name) ($([Math]::Round((Get-Item $destFile).Length / 1KB, 1)) KB)"
    }

    Write-JsonFile (Join-Path $targetDir "version.json") @{
        version   = $manifest.version
        updatedAt = $manifest.updatedAt
        source    = $usedSource
    }

    return @{
        ok      = $true
        version = $manifest.version
        source  = $usedSource
        logs    = $logs
        message = "汉化已成功更新至 v$($manifest.version)（来源：$usedSource）"
    }
}

function Invoke-InstallMP {
    $gameDir = Find-GameDir
    if (-not $gameDir -or -not (Test-Path (Join-Path $gameDir "White Knuckle.exe"))) {
        return @{ ok = $false; message = "未检测到游戏目录。" }
    }
    if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
        return @{ ok = $false; message = "请先退出游戏再安装联机 Mod。" }
    }
    $logs = @()
    $logs += (Ensure-BepInEx $gameDir)

    $cfg = Get-UpdateConfig
    $dst = Join-Path $gameDir "BepInEx\plugins\WK_Simple_Multi-Simple_Multi_Player"
    $tmpZip = Join-Path $env:TEMP "wk_smp.zip"
    Invoke-WebRequest -Uri $cfg.multiplayerModUrl -OutFile $tmpZip -UseBasicParsing -TimeoutSec 30
    if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    Expand-Archive -Path $tmpZip -DestinationPath $dst -Force
    Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue
    $logs += "已下载并安装 Simple Multi Player v$($cfg.multiplayerModVersion)"
    return @{ ok = $true; logs = $logs; message = "联机 Mod (v$($cfg.multiplayerModVersion)) 已安装完成。" }
}

function Invoke-CleanConflicts {
    $gameDir = Find-GameDir
    if (-not $gameDir) { return @{ ok = $false; message = "未检测到游戏目录。" } }
    if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
        return @{ ok = $false; message = "请先退出游戏再清理冲突文件。" }
    }
    $removed = @()
    foreach ($c in @("version.dll", "MelonLoader", "Mods", "UserData", "UserLibs", "AutoTranslator", "BepInEx\plugins\XUnity.AutoTranslator")) {
        $p = Join-Path $gameDir $c
        if (Test-Path $p) {
            Remove-Item $p -Recurse -Force
            $removed += $c
        }
    }
    if ($removed.Count -eq 0) {
        return @{ ok = $true; removed = @(); message = "目录很干净，没有发现冲突文件。" }
    }
    return @{ ok = $true; removed = $removed; message = "已清理 $($removed.Count) 项冲突文件：" + ($removed -join ", ") }
}

function Invoke-Uninstall([bool]$removeAll) {
    $gameDir = Find-GameDir
    if (-not $gameDir) { return @{ ok = $false; message = "未检测到游戏目录。" } }
    if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
        return @{ ok = $false; message = "请先退出游戏再执行卸载。" }
    }
    if ($removeAll) {
        foreach ($x in @("BepInEx", "winhttp.dll", "doorstop_config.ini", ".doorstop_version", "von6000")) {
            $p = Join-Path $gameDir $x
            if (Test-Path $p) { Remove-Item $p -Recurse -Force }
        }
        return @{ ok = $true; message = "已彻底移除 BepInEx、汉化与联机 Mod，游戏已还原为纯净原版。" }
    } else {
        $p = Join-Path $gameDir "BepInEx\plugins\WhiteKnuckleCN"
        if (Test-Path $p) { Remove-Item $p -Recurse -Force }
        return @{ ok = $true; message = "已仅卸载中文汉化插件（BepInEx 与联机 Mod 保持完好）。" }
    }
}

function Read-CaseSensitiveDict($path) {
    $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $ser.MaxJsonLength = 67108864
    return $ser.Deserialize($raw, [System.Collections.Generic.Dictionary[string, string]])
}

function Write-CaseSensitiveDict($path, $dict) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("{")
    $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $ser.MaxJsonLength = 67108864
    $keys = New-Object System.Collections.Generic.List[string]($dict.Keys)
    for ($i = 0; $i -lt $keys.Count; $i++) {
        $k = $keys[$i]
        $v = $dict[$k]
        $comma = if ($i -lt $keys.Count - 1) { "," } else { "" }
        [void]$sb.AppendLine("  " + $ser.Serialize($k) + ": " + $ser.Serialize($v) + $comma)
    }
    [void]$sb.AppendLine("}")
    [System.IO.File]::WriteAllText($path, $sb.ToString(), $Utf8NoBom)
}

function Invoke-SearchDict($query) {
    $gameDir = Find-GameDir
    $uiPath = Join-Path $gameDir "BepInEx\plugins\WhiteKnuckleCN\zh_ui.json"
    if (-not (Test-Path $uiPath)) {
        $uiPath = Join-Path $RootDir "payload\WhiteKnuckleCN\zh_ui.json"
    }
    if (-not (Test-Path $uiPath)) { return @{ ok = $false; items = @(); message = "未找到 zh_ui.json" } }
    $q = if ($query) { $query.Trim() } else { "" }
    if ($q.Length -lt 1) { return @{ ok = $true; items = @() } }
    $dict = Read-CaseSensitiveDict $uiPath
    $hits = New-Object System.Collections.ArrayList
    foreach ($kv in $dict.GetEnumerator()) {
        if ($kv.Key.IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
            ($kv.Value -and $kv.Value.IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)) {
            [void]$hits.Add(@{ key = $kv.Key; value = $kv.Value })
            if ($hits.Count -ge 40) { break }
        }
    }
    return @{ ok = $true; items = $hits; file = $uiPath }
}

function Invoke-EditDict($key, $newVal) {
    $gameDir = Find-GameDir
    $targets = @()
    if ($gameDir) {
        $p1 = Join-Path $gameDir "BepInEx\plugins\WhiteKnuckleCN\zh_ui.json"
        if (Test-Path $p1) { $targets += $p1 }
    }
    $p2 = Join-Path $RootDir "payload\WhiteKnuckleCN\zh_ui.json"
    if (Test-Path $p2) { $targets += $p2 }
    if ($targets.Count -eq 0) { return @{ ok = $false; message = "未找到可写入的词库文件。" } }

    foreach ($tp in $targets) {
        $dict = Read-CaseSensitiveDict $tp
        $dict[$key] = $newVal
        Write-CaseSensitiveDict $tp $dict
    }
    return @{ ok = $true; message = "已保存修改！如游戏开着，进游戏按 F9（若旧词已在屏幕上再连按两下 F10）即可生效。" }
}

# === CLI one-click update mode ===
if ($CliUpdateOnly) {
    Write-Host "====================================================="
    Write-Host "  White Knuckle 简体中文汉化 - 一键更新程序"
    Write-Host "====================================================="
    $st = Get-StatusObj
    Write-Host "游戏目录: $($st.gameDir)"
    Write-Host "当前版本: $($st.cnVersion)"
    try {
        $res = Invoke-InstallOrUpdateCN $true
        if ($res.ok) {
            foreach ($l in $res.logs) { Write-Host "  [OK] $l" }
            Write-Host "`n完成：$($res.message)" -ForegroundColor Green
            exit 0
        } else {
            Write-Host "`n提示：$($res.message)" -ForegroundColor Yellow
            exit 1
        }
    } catch {
        Write-Host "`n更新失败：$($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}

# === Local Web Control Center mode ===
$listener = New-Object System.Net.HttpListener
$prefix = "http://127.0.0.1:$Port/"
$listener.Prefixes.Add($prefix)
try {
    $listener.Start()
} catch {
    Write-Host "端口 $Port 已被占用，尝试直接打开已有控制中心..."
    exit 0
}

Write-Host "WhiteKnuckle 汉化控制中心已启动: $prefix"
Write-Host "关闭此窗口即可停止本地服务。"

function Send-Response($ctx, [string]$body, [string]$contentType = "application/json; charset=utf-8", [int]$code = 200) {
    $bytes = $Utf8NoBom.GetBytes($body)
    $ctx.Response.StatusCode = $code
    $ctx.Response.ContentType = $contentType
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.Headers.Add("Cache-Control", "no-store")
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $ctx.Response.OutputStream.Close()
}

$htmlPath = Join-Path $ScriptDir "index.html"

try {
    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        $req = $ctx.Request
        $path = $req.Url.AbsolutePath.ToLower()
        try {
            if ($path -eq "/" -or $path -eq "/index.html") {
                $html = [System.IO.File]::ReadAllText($htmlPath, [System.Text.Encoding]::UTF8)
                Send-Response $ctx $html "text/html; charset=utf-8" 200
            }
            elseif ($path -eq "/api/status") {
                Send-Response $ctx ((Get-StatusObj) | ConvertTo-Json -Depth 6)
            }
            elseif ($path -eq "/api/check-update") {
                $script:ResolvedRef = $null
                $script:RefAttempted = $false
                Send-Response $ctx ((Invoke-CheckUpdate) | ConvertTo-Json -Depth 6)
            }
            elseif ($path -eq "/api/update-cn" -and $req.HttpMethod -eq "POST") {
                $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                $body = $sr.ReadToEnd()
                $preferRemote = $true
                if ($body) {
                    $jb = $body | ConvertFrom-Json
                    if ($null -ne $jb.preferRemote) { $preferRemote = [bool]$jb.preferRemote }
                }
                Send-Response $ctx ((Invoke-InstallOrUpdateCN $preferRemote) | ConvertTo-Json -Depth 6)
            }
            elseif ($path -eq "/api/install-mp" -and $req.HttpMethod -eq "POST") {
                Send-Response $ctx ((Invoke-InstallMP) | ConvertTo-Json -Depth 6)
            }
            elseif ($path -eq "/api/clean-conflicts" -and $req.HttpMethod -eq "POST") {
                Send-Response $ctx ((Invoke-CleanConflicts) | ConvertTo-Json -Depth 6)
            }
            elseif ($path -eq "/api/uninstall-cn" -and $req.HttpMethod -eq "POST") {
                Send-Response $ctx ((Invoke-Uninstall $false) | ConvertTo-Json -Depth 6)
            }
            elseif ($path -eq "/api/uninstall-all" -and $req.HttpMethod -eq "POST") {
                Send-Response $ctx ((Invoke-Uninstall $true) | ConvertTo-Json -Depth 6)
            }
            elseif ($path -eq "/api/set-game-dir" -and $req.HttpMethod -eq "POST") {
                $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                $jb = ($sr.ReadToEnd()) | ConvertFrom-Json
                if ($jb.gameDir -and (Test-Path (Join-Path $jb.gameDir "White Knuckle.exe"))) {
                    Write-JsonFile $StateFile @{ gameDir = $jb.gameDir }
                    Send-Response $ctx ((@{ ok = $true; message = "游戏目录已更新为：$($jb.gameDir)" }) | ConvertTo-Json -Depth 4)
                } else {
                    Send-Response $ctx ((@{ ok = $false; message = "该路径下未找到 White Knuckle.exe，请检查路径。" }) | ConvertTo-Json -Depth 4)
                }
            }
            elseif ($path -eq "/api/set-repo" -and $req.HttpMethod -eq "POST") {
                $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                $jb = ($sr.ReadToEnd()) | ConvertFrom-Json
                $cfg = Get-UpdateConfig
                $cfg.repo = $jb.repo.Trim()
                Write-JsonFile (Join-Path $RootDir "update_source.json") $cfg
                Send-Response $ctx ((@{ ok = $true; message = "更新仓库已保存为：$($cfg.repo)" }) | ConvertTo-Json -Depth 4)
            }
            elseif ($path -eq "/api/search-dict") {
                $q = [System.Uri]::UnescapeDataString(($req.QueryString["q"] + ""))
                Send-Response $ctx ((Invoke-SearchDict $q) | ConvertTo-Json -Depth 6)
            }
            elseif ($path -eq "/api/edit-dict" -and $req.HttpMethod -eq "POST") {
                $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                $jb = ($sr.ReadToEnd()) | ConvertFrom-Json
                Send-Response $ctx ((Invoke-EditDict $jb.key $jb.value) | ConvertTo-Json -Depth 4)
            }
            elseif ($path -eq "/api/shutdown" -and $req.HttpMethod -eq "POST") {
                Send-Response $ctx ((@{ ok = $true }) | ConvertTo-Json)
                break
            }
            else {
                Send-Response $ctx '{"ok":false,"message":"Not Found"}' "application/json; charset=utf-8" 404
            }
        } catch {
            $err = @{ ok = $false; message = $_.Exception.Message } | ConvertTo-Json -Depth 4
            Send-Response $ctx $err "application/json; charset=utf-8" 500
        }
    }
} finally {
    $listener.Stop()
    $listener.Close()
}
