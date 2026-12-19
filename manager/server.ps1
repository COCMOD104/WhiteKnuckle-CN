param(
    [int]$Port = 3488,
    [switch]$CliUpdateOnly
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.Web.Extensions

$ScriptDir   = Split-Path -Parent $MyInvocation.MyCommand.Path
$RootDir     = Split-Path -Parent $ScriptDir
$Utf8NoBom   = New-Object System.Text.UTF8Encoding($false)
$Utf8Strict  = New-Object System.Text.UTF8Encoding($false, $true)
$StateFile   = Join-Path $RootDir "local_state.json"
$RequiredCnFiles = @('WhiteKnuckleCN.dll', 'zh_ui.json', 'zh_loc.json', 'zh_lore.json', 'zh_regex.json')

# Generate per-session random auth token for local Web API write protection
$rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
$tokenBytes = New-Object byte[] 16
$rng.GetBytes($tokenBytes)
$rng.Dispose()
$script:AuthToken = ([System.BitConverter]::ToString($tokenBytes) -replace '-', '').ToLower()

function Decode-Utf8Strict([byte[]]$bytes) {
    if (-not $bytes -or $bytes.Length -eq 0) { return "" }
    $start = 0
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $start = 3
    }
    return $Utf8Strict.GetString($bytes, $start, $bytes.Length - $start)
}

function Parse-JsonStrict([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "JSON 内容为空" }
    if ([int]$raw[0] -eq 0xFEFF) { $raw = $raw.Substring(1) }
    $obj = ($raw | ConvertFrom-Json)
    if ($null -eq $obj) { throw "JSON 解析结果为空" }
    return $obj
}

function Read-JsonFile($path) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $null }
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $raw = Decode-Utf8Strict $bytes
    return (Parse-JsonStrict $raw)
}

function Read-JsonFileSafe($path) {
    try { return (Read-JsonFile $path) } catch { return $null }
}

function Test-JsonFileSyntax($path) {
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $raw = Decode-Utf8Strict $bytes
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "JSON 文件为空：$path" }
    $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $ser.MaxJsonLength = 67108864
    $name = [System.IO.Path]::GetFileName($path).ToLower()
    if ($name -eq 'zh_ui.json' -or $name -eq 'zh_lore.json') {
        $d = $ser.Deserialize($raw, [System.Collections.Generic.Dictionary[string, string]])
        if ($null -eq $d -or $d.Count -eq 0) { throw "$name 词库为空或结构无效" }
    } elseif ($name -eq 'zh_loc.json') {
        $d = $ser.Deserialize($raw, [System.Collections.Generic.Dictionary[string, System.Collections.Generic.Dictionary[string, string]]])
        if ($null -eq $d -or $d.Count -eq 0) { throw "$name 本地化分组字典为空或结构无效" }
        $nonEmpty = $false
        foreach ($kv in $d.GetEnumerator()) {
            if ($null -ne $kv.Value -and $kv.Value.Count -gt 0) { $nonEmpty = $true; break }
        }
        if (-not $nonEmpty) { throw "$name 没有任何有效词条" }
    } elseif ($name -eq 'zh_regex.json') {
        $arr = $ser.DeserializeObject($raw)
        if ($null -eq $arr -or -not ($arr -is [System.Array]) -or $arr.Length -eq 0) {
            throw "zh_regex.json 必须为非空规则数组"
        }
        $timeout = [TimeSpan]::FromMilliseconds(150)
        for ($i = 0; $i -lt $arr.Length; $i++) {
            $item = $arr[$i]
            if (-not ($item -is [System.Collections.IDictionary])) {
                throw "zh_regex.json 第 $i 项不是合法对象"
            }
            if (-not $item.ContainsKey("pattern") -or -not $item.ContainsKey("replacement")) {
                throw "zh_regex.json 第 $i 项缺少 pattern 或 replacement"
            }
            $pat = $item["pattern"]
            $rep = $item["replacement"]
            if (-not ($pat -is [string]) -or [string]::IsNullOrEmpty($pat) -or -not ($rep -is [string])) {
                throw "zh_regex.json 第 $i 项 pattern/replacement 类型无效"
            }
            $null = New-Object System.Text.RegularExpressions.Regex($pat, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase, $timeout)
        }
    } else {
        $obj = $ser.DeserializeObject($raw)
        if ($null -eq $obj) { throw "$name JSON 内容为空" }
    }
}

function Write-JsonFile($path, $obj) {
    $parent = Split-Path -Parent $path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    $json = $obj | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($path, $json, $Utf8NoBom)
}

function Get-FileSha256($path) {
    return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToUpper()
}

function To-StrictBool($val, [bool]$defaultVal) {
    if ($null -eq $val) { return $defaultVal }
    if ($val -is [bool]) { return $val }
    if ($val -is [string]) {
        $t = $val.Trim().ToLower()
        if ($t -eq 'true' -or $t -eq '1') { return $true }
        if ($t -eq 'false' -or $t -eq '0') { return $false }
        throw "非法布尔参数：$val"
    }
    return [bool]$val
}

function Try-ParseVersion($v) {
    if (-not $v) { return $null }
    $clean = ($v.ToString().Trim() -replace '^[vV]', '')
    if ($clean -match '^(\d+)\.(\d+)(?:\.(\d+))?(?:\.(\d+))?$') {
        $a = [int]$Matches[1]
        $b = [int]$Matches[2]
        $c = if ($Matches[3]) { [int]$Matches[3] } else { 0 }
        $d = if ($Matches[4]) { [int]$Matches[4] } else { 0 }
        return New-Object System.Version($a, $b, $c, $d)
    }
    return $null
}

function Compare-SemVer($vA, $vB) {
    $pa = Try-ParseVersion $vA
    $pb = Try-ParseVersion $vB
    if ($null -eq $pa -or $null -eq $pb) { return $null }
    return $pa.CompareTo($pb)
}

function Test-ValidRepoSlug([string]$repo) {
    if ([string]::IsNullOrWhiteSpace($repo)) { return $false }
    if ($repo -match 'YOUR_GITHUB_USER') { return $false }
    return ($repo -match '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')
}

function Test-ValidGameDir([string]$dir) {
    if ([string]::IsNullOrWhiteSpace($dir)) { return $false }
    try {
        return (Test-Path -LiteralPath (Join-Path $dir "White Knuckle.exe"))
    } catch { return $false }
}

function Invoke-WithGameLock([string]$gameDir, [scriptblock]$Action) {
    $norm = [System.IO.Path]::GetFullPath($gameDir).TrimEnd('\').ToLowerInvariant()
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $h = ([System.BitConverter]::ToString($sha.ComputeHash($Utf8NoBom.GetBytes($norm))) -replace '-', '').Substring(0, 16)
    } finally { $sha.Dispose() }
    $mutexName = "Local\WhiteKnuckleCN_Lock_$h"
    $mutex = New-Object System.Threading.Mutex($false, $mutexName)
    $acquired = $false
    try {
        try {
            $acquired = $mutex.WaitOne(2000)
        } catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
        }
        if (-not $acquired) {
            throw "检测到另一个控制中心或命令行更新窗口正在操作该游戏目录，请等待其完成后再试。"
        }
        return (& $Action)
    } finally {
        if ($acquired) {
            try { $mutex.ReleaseMutex() } catch {}
        }
        $mutex.Dispose()
    }
}

function Find-GameDir {
    $st = Read-JsonFileSafe $StateFile
    if ($st -and $st.gameDir -and (Test-ValidGameDir $st.gameDir)) {
        return $st.gameDir
    }
    try {
        $steamPath = (Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
        if ($steamPath) {
            $steamPath = $steamPath -replace '/', '\'
            $cands = @($steamPath)
            $vdf = Join-Path $steamPath 'steamapps\libraryfolders.vdf'
            if (Test-Path -LiteralPath $vdf) {
                $content = [System.IO.File]::ReadAllText($vdf, [System.Text.Encoding]::UTF8)
                $matches = [regex]::Matches($content, '"path"\s+"([^"]+)"')
                foreach ($m in $matches) {
                    $cands += ($m.Groups[1].Value -replace '\\\\', '\')
                }
            }
            foreach ($lib in ($cands | Select-Object -Unique)) {
                $tryDir = Join-Path $lib 'steamapps\common\White Knuckle'
                if (Test-ValidGameDir $tryDir) { return $tryDir }
            }
        }
    } catch {}
    foreach ($drv in @('C','D','E','F','G')) {
        foreach ($sub in @('SteamLibrary\steamapps\common\White Knuckle', 'Program Files (x86)\Steam\steamapps\common\White Knuckle', 'Steam\steamapps\common\White Knuckle')) {
            $tryDir = "${drv}:\$sub"
            if (Test-ValidGameDir $tryDir) { return $tryDir }
        }
    }
    return ""
}

function Get-UpdateConfig {
    return (Read-JsonFileSafe (Join-Path $RootDir "update_source.json"))
}

function Is-RemoteConfigured($cfg) {
    if (-not $cfg -or -not $cfg.repo) { return $false }
    return (Test-ValidRepoSlug $cfg.repo)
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
        $req.UserAgent = "WhiteKnuckleCN-Manager/1.2"
        $req.Timeout = 3000
        $resp = $req.GetResponse()
        $ms = New-Object System.IO.MemoryStream
        $resp.GetResponseStream().CopyTo($ms)
        $resp.Close()
        $obj = Parse-JsonStrict (Decode-Utf8Strict $ms.ToArray())
        if ($obj -and $obj.sha -and ($obj.sha -match '^[0-9a-fA-F]{40}$')) {
            $script:ResolvedRef = $obj.sha
            return $script:ResolvedRef
        }
    } catch {}
    return $cfg.branch
}

function Fetch-RemoteBytes($relPath, [scriptblock]$Validator = $null) {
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
            $req.UserAgent = "WhiteKnuckleCN-Manager/1.2"
            $req.Timeout = 6000
            $req.ReadWriteTimeout = 10000
            $resp = $req.GetResponse()
            $ms = New-Object System.IO.MemoryStream
            $resp.GetResponseStream().CopyTo($ms)
            $resp.Close()
            $bytes = $ms.ToArray()
            if (-not $bytes -or $bytes.Length -eq 0) { throw "空响应" }
            if ($null -ne $Validator) {
                $ok = & $Validator $bytes
                if (-not $ok) { throw "内容校验未通过" }
            }
            $script:WorkingMirrorTpl = $tpl
            return @{ bytes = $bytes; url = $url; mirror = $tpl }
        } catch {
            if ($tpl -eq $script:WorkingMirrorTpl) { $script:WorkingMirrorTpl = $null }
            continue
        }
    }
    return $null
}

function Validate-ManifestObj($m) {
    if (-not $m) { throw "manifest.json 为空" }
    if (-not (Try-ParseVersion $m.version)) { throw "manifest.json 版本号格式无效：$($m.version)" }
    $fileList = @($m.files)
    if ($fileList.Count -ne $RequiredCnFiles.Count) {
        throw "manifest.json 文件数量异常（预期 $($RequiredCnFiles.Count) 个，实际 $($fileList.Count) 个）"
    }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($f in $fileList) {
        if (-not $f -or -not $f.name -or ($f.name -notin $RequiredCnFiles)) {
            throw "manifest.json 包含未授权或缺失的文件名：$($f.name)"
        }
        if (-not $seen.Add($f.name)) {
            throw "manifest.json 包含重复文件条目：$($f.name)"
        }
        $expectedPath = "payload/WhiteKnuckleCN/$($f.name)"
        if ($f.path -ne $expectedPath) {
            throw "manifest.json 文件路径异常：$($f.path)"
        }
        if (-not $f.sha256 -or -not ($f.sha256 -match '^[0-9a-fA-F]{64}$')) {
            throw "manifest.json 缺少有效 SHA-256：$($f.name)"
        }
        if ($null -eq $f.size -or [long]$f.size -le 0 -or [long]$f.size -gt 20971520) {
            throw "manifest.json 文件大小异常：$($f.name)"
        }
    }
    foreach ($reqName in $RequiredCnFiles) {
        if (-not $seen.Contains($reqName)) {
            throw "manifest.json 缺少必需文件：$reqName"
        }
    }
    return $true
}

function Get-ConflictItems($gameDir) {
    $items = New-Object 'System.Collections.Generic.List[string]'
    if (-not $gameDir -or -not (Test-Path -LiteralPath $gameDir)) { return $items.ToArray() }
    foreach ($c in @("version.dll", "MelonLoader", "AutoTranslator", "BepInEx\plugins\XUnity.AutoTranslator")) {
        $p = Join-Path $gameDir $c
        if (Test-Path -LiteralPath $p) { $items.Add($c) }
    }
    return $items.ToArray()
}

function Get-ThirdPartyBepInExPlugins($gameDir) {
    $others = New-Object 'System.Collections.Generic.List[string]'
    $plugRoot = Join-Path $gameDir "BepInEx\plugins"
    if (-not (Test-Path -LiteralPath $plugRoot)) { return $others.ToArray() }
    $managed = @("WhiteKnuckleCN", "WK_Simple_Multi-Simple_Multi_Player")
    foreach ($item in (Get-ChildItem -LiteralPath $plugRoot -ErrorAction SilentlyContinue)) {
        if ($item.Name -notin $managed) {
            $others.Add($item.Name)
        }
    }
    return $others.ToArray()
}

function Get-BepInExState($gameDir) {
    $bepCore = Join-Path $gameDir "BepInEx\core\BepInEx.dll"
    $winhttp = Join-Path $gameDir "winhttp.dll"
    $hasCore = Test-Path -LiteralPath $bepCore
    $hasWinhttp = Test-Path -LiteralPath $winhttp

    if (-not $hasCore -and -not $hasWinhttp) {
        return @{ state = "missing"; message = "未安装 BepInEx" }
    }
    if ($hasWinhttp -and -not $hasCore) {
        return @{ state = "unknown_loader"; message = "检测到未知来源的 winhttp.dll（但缺少 BepInEx\core\BepInEx.dll），为防覆盖其他加载器已停止自动写入，请先手动备份或移走 winhttp.dll。" }
    }
    if ($hasCore -and -not $hasWinhttp) {
        return @{ state = "partial"; message = "检测到残缺的 BepInEx（有 BepInEx.dll 但缺少 winhttp.dll），请先检查或重装 BepInEx 5。" }
    }
    try {
        $fvi = (Get-Item -LiteralPath $bepCore).VersionInfo
        $verStr = $fvi.FileVersion
        if ([string]::IsNullOrWhiteSpace($verStr)) {
            return @{ state = "unknown"; message = "检测到 BepInEx.dll 但无法读取其版本信息，为安全起见已停止自动覆盖，请先确认是否为 BepInEx 5。" }
        }
        if ($verStr -notmatch '^5\.') {
            return @{ state = "incompatible"; message = "检测到非 BepInEx 5.x 版本（当前：$verStr），本汉化仅适配 BepInEx 5。" }
        }
        return @{ state = "ready"; version = $verStr; message = "BepInEx 已就绪" }
    } catch {
        return @{ state = "unknown"; message = "无法读取 BepInEx.dll 版本信息（$($_.Exception.Message)），已停止自动操作。" }
    }
}

function Get-StatusObj {
    $gameDir = Find-GameDir
    $gameFound = Test-ValidGameDir $gameDir
    $running = [bool](Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue)
    $localManifest = Read-JsonFileSafe (Join-Path $RootDir "manifest.json")
    $cfg = Get-UpdateConfig

    $bepInstalled = $false
    $cnInstalled  = $false
    $cnVersion    = "未安装"
    $mpInstalled  = $false
    $mpVersion    = "未安装"
    $fontMode     = "默认系统等线 (Deng.ttf)"
    $conflicts    = @()
    $otherPlugins = @()

    if ($gameFound) {
        $bepSt = Get-BepInExState $gameDir
        $bepInstalled = ($bepSt.state -eq "ready")
        $cnDir = Join-Path $gameDir "BepInEx\plugins\WhiteKnuckleCN"
        if (Test-Path -LiteralPath (Join-Path $cnDir "WhiteKnuckleCN.dll")) {
            $cnInstalled = $true
            $verPath = Join-Path $cnDir "version.json"
            $verFile = Read-JsonFileSafe $verPath
            if ($verFile -and $verFile.version) {
                $cnVersion = $verFile.version
            } elseif (Test-Path -LiteralPath $verPath) {
                $cnVersion = "未知（version.json 损坏）"
            } else {
                $cnVersion = "已安装 (未知小版本)"
            }
            if (Test-Path -LiteralPath (Join-Path $cnDir "font.ttf")) {
                $fontMode = "自定义字体 (font.ttf)"
            }
        }
        $plugRoot = Join-Path $gameDir "BepInEx\plugins"
        if (Test-Path -LiteralPath $plugRoot) {
            $mpDirs = @(Get-ChildItem -LiteralPath $plugRoot -Recurse -Filter "WKMultiPlayerMod.dll" -ErrorAction SilentlyContinue)
            if ($mpDirs.Count -gt 0) {
                $mpInstalled = $true
                $mpFolder = Split-Path -Parent $mpDirs[0].FullName
                $mjson = Read-JsonFileSafe (Join-Path $mpFolder "manifest.json")
                $mpVersion = if ($mjson -and $mjson.version_number) { $mjson.version_number } else { "已安装" }
                if ($mpDirs.Count -gt 1) { $mpVersion = "$mpVersion (警告: 存在 $($mpDirs.Count) 份重复副本)" }
            }
        }
        $conflicts = @(Get-ConflictItems $gameDir)
        $otherPlugins = @(Get-ThirdPartyBepInExPlugins $gameDir)
    }

    return @{
        gameDir          = $gameDir
        gameFound        = $gameFound
        gameRunning      = $running
        bepInstalled     = $bepInstalled
        cnInstalled      = $cnInstalled
        cnVersion        = $cnVersion
        mpInstalled      = $mpInstalled
        mpVersion        = $mpVersion
        fontMode         = $fontMode
        conflicts        = @($conflicts)
        otherPlugins     = @($otherPlugins)
        bundledVersion   = if ($localManifest) { $localManifest.version } else { "未知" }
        bundledChangelog = if ($localManifest) { @($localManifest.changelog) } else { @() }
        bundledHistory   = if ($localManifest -and $localManifest.history) { @($localManifest.history) } else { @() }
        remoteConfigured = (Is-RemoteConfigured $cfg)
        remoteRepo       = if ($cfg -and (Test-ValidRepoSlug $cfg.repo)) { $cfg.repo } else { "" }
        remoteBranch     = if ($cfg -and $cfg.branch) { $cfg.branch } else { "main" }
    }
}

function Invoke-CheckUpdate {
    $cfg = Get-UpdateConfig
    $localManifest = Read-JsonFileSafe (Join-Path $RootDir "manifest.json")
    $st = Get-StatusObj
    if (-not (Is-RemoteConfigured $cfg)) {
        $localVer = if ($localManifest) { $localManifest.version } else { "未知" }
        $cmp = Compare-SemVer $localVer $st.cnVersion
        $hasUpd = (-not $st.cnInstalled) -or ($null -eq $cmp) -or ($cmp -gt 0)
        return @{
            ok        = $true
            source    = "local"
            latest    = $localVer
            current   = $st.cnVersion
            hasUpdate = $hasUpd
            updatedAt = if ($localManifest) { $localManifest.updatedAt } else { "" }
            changelog = if ($localManifest) { @($localManifest.changelog) } else { @() }
            history   = if ($localManifest -and $localManifest.history) { @($localManifest.history) } else { @() }
            message   = "尚未配置 GitHub 远端仓库，当前对比本地内置包 v$localVer。"
        }
    }
    $res = Fetch-RemoteBytes "manifest.json" {
        param($b)
        try {
            $m = Parse-JsonStrict (Decode-Utf8Strict $b)
            return (Validate-ManifestObj $m)
        } catch { return $false }
    }
    if (-not $res) {
        return @{
            ok        = $false
            source    = "remote_error"
            latest    = if ($localManifest) { $localManifest.version } else { "未知" }
            current   = $st.cnVersion
            hasUpdate = $false
            changelog = @()
            history   = if ($localManifest -and $localManifest.history) { @($localManifest.history) } else { @() }
            message   = "无法连接 GitHub 及国内镜像线路（或远端清单校验未通过），可先使用本地离线包。"
        }
    }
    $remote = Parse-JsonStrict (Decode-Utf8Strict $res.bytes)
    $cmp = Compare-SemVer $remote.version $st.cnVersion
    $hasUpd = (-not $st.cnInstalled) -or ($null -eq $cmp) -or ($cmp -gt 0)
    $msg = if (-not $st.cnInstalled) {
        "尚未安装汉化，云端最新为 v$($remote.version)（$($remote.updatedAt)）"
    } elseif ($null -eq $cmp) {
        "本地版本状态无法识别（$($st.cnVersion)），可点更新修复至 v$($remote.version)"
    } elseif ($cmp -gt 0) {
        "发现新版 v$($remote.version)（$($remote.updatedAt)）"
    } elseif ($cmp -lt 0) {
        "当前本地版本 v$($st.cnVersion) 高于云端 v$($remote.version)（不会自动降级）"
    } else {
        "当前已是最新版本 v$($remote.version)"
    }
    return @{
        ok        = $true
        source    = "remote"
        mirrorUrl = $res.url
        latest    = $remote.version
        current   = $st.cnVersion
        hasUpdate = $hasUpd
        updatedAt = $remote.updatedAt
        changelog = @($remote.changelog)
        history   = if ($remote.history) { @($remote.history) } else { @() }
        message   = $msg
    }
}

function Copy-BepInExPreservingConfigs([string]$srcRoot, [string]$dstRoot) {
    $preserveRel = @("doorstop_config.ini", "BepInEx\config\BepInEx.cfg")
    $srcNorm = [System.IO.Path]::GetFullPath($srcRoot).TrimEnd('\')
    foreach ($item in (Get-ChildItem -LiteralPath $srcRoot -Recurse -Force)) {
        $rel = $item.FullName.Substring($srcNorm.Length).TrimStart('\')
        $dstPath = Join-Path $dstRoot $rel
        if ($item.PSIsContainer) {
            if (-not (Test-Path -LiteralPath $dstPath)) {
                New-Item -ItemType Directory -Force -Path $dstPath | Out-Null
            }
        } else {
            if (($preserveRel -contains $rel) -and (Test-Path -LiteralPath $dstPath)) {
                continue
            }
            $parent = Split-Path -Parent $dstPath
            if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                New-Item -ItemType Directory -Force -Path $parent | Out-Null
            }
            Copy-Item -LiteralPath $item.FullName -Destination $dstPath -Force
        }
    }
}

function Ensure-BepInEx($gameDir) {
    $bepSt = Get-BepInExState $gameDir
    if ($bepSt.state -eq "ready") { return $bepSt.message }
    if ($bepSt.state -ne "missing") {
        throw $bepSt.message
    }

    $localBase = Join-Path $RootDir "payload\bepinex_base"
    if (Test-Path -LiteralPath $localBase) {
        Copy-BepInExPreservingConfigs $localBase $gameDir
        return "已自动安装内置 BepInEx 5.4.23.6（保留已有配置文件）"
    }
    $guid = [System.Guid]::NewGuid().ToString("N")
    $tmpZip = Join-Path $env:TEMP "BepInEx_wk_$guid.zip"
    $stageBep = Join-Path $env:TEMP "BepInEx_stage_$guid"
    $urls = @(
        "https://ghfast.top/https://github.com/BepInEx/BepInEx/releases/download/v5.4.23.6/BepInEx_win_x64_5.4.23.6.zip",
        "https://gh-proxy.com/https://github.com/BepInEx/BepInEx/releases/download/v5.4.23.6/BepInEx_win_x64_5.4.23.6.zip",
        "https://github.com/BepInEx/BepInEx/releases/download/v5.4.23.6/BepInEx_win_x64_5.4.23.6.zip"
    )
    $ok = $false
    try {
        foreach ($u in $urls) {
            try {
                Invoke-WebRequest -Uri $u -OutFile $tmpZip -UseBasicParsing -TimeoutSec 25
                if ((Test-Path -LiteralPath $tmpZip) -and (Get-Item -LiteralPath $tmpZip).Length -gt 100000) {
                    $ok = $true
                    break
                }
            } catch {}
        }
        if (-not $ok) { throw "未找到本地 BepInEx 底座且在线下载失败" }
        New-Item -ItemType Directory -Force -Path $stageBep | Out-Null
        Expand-Archive -LiteralPath $tmpZip -DestinationPath $stageBep -Force
        if (-not (Test-Path -LiteralPath (Join-Path $stageBep "BepInEx\core\BepInEx.dll"))) {
            throw "下载的 BepInEx 压缩包结构异常，已中止安装"
        }
        Copy-BepInExPreservingConfigs $stageBep $gameDir
        return "已在线安装 BepInEx 5.4.23.6（保留已有配置文件）"
    } finally {
        Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $stageBep -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-InstallOrUpdateCN([bool]$preferRemote, [bool]$allowDowngrade = $false) {
    $gameDir = Find-GameDir
    if (-not (Test-ValidGameDir $gameDir)) {
        return @{ ok = $false; message = "未检测到 White Knuckle 游戏目录，请先在页面上方指定游戏路径。" }
    }
    return (Invoke-WithGameLock $gameDir {
        if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
            return @{ ok = $false; message = "检测到游戏正在运行，请先完全退出 White Knuckle 再点更新（避免 DLL 文件被占用）。" }
        }

        $logs = @()
        $cfg = Get-UpdateConfig
        $useRemote = $preferRemote -and (Is-RemoteConfigured $cfg)
        $manifest = $null
        $usedSource = "本地内置包"

        if ($useRemote) {
            $script:ResolvedRef = $null
            $script:RefAttempted = $false
            $mRes = Fetch-RemoteBytes "manifest.json" {
                param($b)
                try {
                    $m = Parse-JsonStrict (Decode-Utf8Strict $b)
                    return (Validate-ManifestObj $m)
                } catch { return $false }
            }
            if ($mRes) {
                $manifest = Parse-JsonStrict (Decode-Utf8Strict $mRes.bytes)
                $usedSource = "云端仓库 ($($cfg.repo))"
            } else {
                $logs += "云端线路不可达，自动回退到本地内置包检查。"
                $useRemote = $false
            }
        }
        if (-not $manifest) {
            $manifest = Read-JsonFile (Join-Path $RootDir "manifest.json")
            Validate-ManifestObj $manifest | Out-Null
        }

        $curStatus = Get-StatusObj
        if ($curStatus.cnInstalled -and -not $allowDowngrade) {
            $cmp = Compare-SemVer $manifest.version $curStatus.cnVersion
            if ($null -ne $cmp -and $cmp -lt 0) {
                return @{
                    ok      = $false
                    logs    = $logs
                    message = "已阻止降级：当前已安装 v$($curStatus.cnVersion)，而当前可用包（$usedSource）为较旧的 v$($manifest.version)。"
                }
            }
        }

        # Check BepInEx compatibility BEFORE writing anything
        $bepPre = Get-BepInExState $gameDir
        if ($bepPre.state -ne "ready" -and $bepPre.state -ne "missing") {
            return @{ ok = $false; logs = $logs; message = $bepPre.message }
        }

        # Stage & verify ALL payload files before touching the game directory
        $guid = [System.Guid]::NewGuid().ToString("N")
        $stageDir = Join-Path $env:TEMP "wkcn_stage_$guid"
        $backupDir = Join-Path $env:TEMP "wkcn_backup_$guid"
        $targetDir = Join-Path $gameDir "BepInEx\plugins\WhiteKnuckleCN"
        $hadExistingDir = Test-Path -LiteralPath $targetDir
        $createdTargetDir = $false
        $writtenFiles = @()
        $switched = $false
        $keepBackup = $false

        try {
            New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
            foreach ($f in $manifest.files) {
                $stageFile = Join-Path $stageDir $f.name
                $expectedSha = $f.sha256.ToUpper()
                $expectedSize = [long]$f.size

                if ($useRemote) {
                    $fRes = Fetch-RemoteBytes $f.path {
                        param($b)
                        if ($b.Length -ne $expectedSize) { return $false }
                        $sha = [System.Security.Cryptography.SHA256]::Create()
                        try {
                            $h = ([System.BitConverter]::ToString($sha.ComputeHash($b)) -replace '-', '').ToUpper()
                            return ($h -eq $expectedSha)
                        } finally { $sha.Dispose() }
                    }
                    if (-not $fRes) {
                        throw "下载或校验 $($f.name) 失败（所有镜像均未通过大小/SHA-256 校验），已中止更新，原版本未改动。"
                    }
                    [System.IO.File]::WriteAllBytes($stageFile, $fRes.bytes)
                } else {
                    $srcFile = Join-Path $RootDir ($f.path -replace '/', '\')
                    if (-not (Test-Path -LiteralPath $srcFile)) { throw "缺少本地文件：$srcFile" }
                    Copy-Item -LiteralPath $srcFile -Destination $stageFile -Force
                }

                $actualSize = (Get-Item -LiteralPath $stageFile).Length
                $actualSha  = Get-FileSha256 $stageFile
                if ($actualSize -ne $expectedSize -or $actualSha -ne $expectedSha) {
                    throw "$($f.name) 完整性校验失败（预期 $expectedSize B / $expectedSha），已中止更新，原版本未改动。"
                }
                if ($f.name -like "*.json") {
                    Test-JsonFileSyntax $stageFile
                }
                $logs += "校验通过 $($f.name) ($([Math]::Round($actualSize / 1KB, 1)) KB)"
            }

            if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
                throw "更新准备完成前检测到游戏已启动，已中止写入。"
            }

            $logs += (Ensure-BepInEx $gameDir)

            if ($hadExistingDir) {
                Copy-Item -LiteralPath $targetDir -Destination $backupDir -Recurse -Force
            } else {
                New-Item -ItemType Directory -Force -Path $targetDir | Out-Null
                $createdTargetDir = $true
            }

            $switched = $true
            foreach ($f in $manifest.files) {
                $dst = Join-Path $targetDir $f.name
                Copy-Item -LiteralPath (Join-Path $stageDir $f.name) -Destination $dst -Force
                $writtenFiles += $dst
            }

            # Post-write integrity verification before updating version.json
            foreach ($f in $manifest.files) {
                $dst = Join-Path $targetDir $f.name
                if (-not (Test-Path -LiteralPath $dst)) { throw "写入后复查缺失：$($f.name)" }
                if ((Get-Item -LiteralPath $dst).Length -ne [long]$f.size -or (Get-FileSha256 $dst) -ne $f.sha256.ToUpper()) {
                    throw "写入后复查校验失败：$($f.name)"
                }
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
        } catch {
            $origErr = $_.Exception.Message
            if ($switched) {
                if ($hadExistingDir -and (Test-Path -LiteralPath $backupDir)) {
                    try {
                        if (Test-Path -LiteralPath $targetDir) {
                            Remove-Item -LiteralPath $targetDir -Recurse -Force
                        }
                        Copy-Item -LiteralPath $backupDir -Destination $targetDir -Recurse -Force
                        if (-not (Test-Path -LiteralPath (Join-Path $targetDir "WhiteKnuckleCN.dll"))) {
                            throw "回滚后未检测到原 WhiteKnuckleCN.dll"
                        }
                        throw "$origErr（已自动回滚恢复更新前的旧版本）"
                    } catch {
                        $rbErr = $_.Exception.Message
                        if ($rbErr -like "*已自动回滚恢复更新前的旧版本*") { throw }
                        # NEVER delete backup if rollback failed!
                        $keepBackup = $true
                        throw "$origErr；自动回滚也失败（$rbErr），已永久保留原版本备份于：$backupDir"
                    }
                } else {
                    # First-time install failed: clean up partial files and VERIFY whether leftovers remain
                    $leftovers = @()
                    try {
                        if ($createdTargetDir -and (Test-Path -LiteralPath $targetDir)) {
                            Remove-Item -LiteralPath $targetDir -Recurse -Force -ErrorAction SilentlyContinue
                            if (Test-Path -LiteralPath $targetDir) { $leftovers += $targetDir }
                        } else {
                            foreach ($wf in $writtenFiles) {
                                if (Test-Path -LiteralPath $wf) {
                                    Remove-Item -LiteralPath $wf -Force -ErrorAction SilentlyContinue
                                    if (Test-Path -LiteralPath $wf) { $leftovers += $wf }
                                }
                            }
                        }
                    } catch {
                        if (Test-Path -LiteralPath $targetDir) { $leftovers += $targetDir }
                    }
                    if ($leftovers.Count -gt 0) {
                        throw "$origErr（首次安装失败，部分残留未能自动清理，请手动检查：" + ($leftovers -join "; ") + "）"
                    }
                    throw "$origErr（首次安装失败，已确认清理本次写入的残留文件）"
                }
            }
            throw
        } finally {
            Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
            if (-not $keepBackup -and (Test-Path -LiteralPath $backupDir)) {
                Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    })
}

# Only the project release channel may advance the bundled multiplayer pin.
# A custom translation repo or a translation mirror must not select executable packages.
function Test-MpPin($cfg) {
    $v = $cfg.multiplayerModVersion
    if ($v -isnot [string] -or $v -cnotmatch '\A[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}\z') { return $false }
    $url = "https://thunderstore.io/package/download/WK_Simple_Multi/Simple_Multi_Player/$v/"
    return ($cfg.multiplayerModUrl -is [string] -and $cfg.multiplayerModUrl -ceq $url -and
        $cfg.multiplayerModSha256 -is [string] -and $cfg.multiplayerModSha256 -match '\A[0-9a-fA-F]{64}\z' -and
        ($cfg.multiplayerModSize -is [int] -or $cfg.multiplayerModSize -is [long]) -and $cfg.multiplayerModSize -gt 0 -and $cfg.multiplayerModSize -le 52428800)
}

$script:MpPin = $null
function Get-MpTarget([switch]$Refresh) {
    if ($script:MpPin -and -not $Refresh) { return $script:MpPin }
    $pin = Get-UpdateConfig
    if (-not (Test-MpPin $pin)) { throw "联机包配置无效，请重新下载完整控制中心。" }
    if ($script:MpPin) { $pin = $script:MpPin }
    try {
        $url = 'https://raw.githubusercontent.com/COCMOD104/WhiteKnuckle-CN/main/update_source.json'
        $res = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 5 -MaximumRedirection 0
        $remote = Parse-JsonStrict $res.Content
        if ((Test-MpPin $remote) -and (Compare-SemVer $remote.multiplayerModVersion $pin.multiplayerModVersion) -gt 0) {
            $pin = $remote
        }
    } catch {
        # Keep the last validated version when GitHub is unreachable.
    }
    $script:MpPin = $pin
    return $pin
}

function Test-MpInstallTargetSafe([string]$gameDir, $cfg) {
    $expectedDst = Join-Path $gameDir "BepInEx\plugins\WK_Simple_Multi-Simple_Multi_Player"
    $expectedNorm = [System.IO.Path]::GetFullPath($expectedDst).TrimEnd('\')
    $plugRoot = Join-Path $gameDir "BepInEx\plugins"
    $targetVer = $cfg.multiplayerModVersion

    if (-not $cfg -or -not $cfg.multiplayerModUrl -or -not (Try-ParseVersion $targetVer)) {
        return @{ ok = $false; message = "update_source.json 缺少有效的联机 Mod 下载地址或版本号，请重新下载最新版完整控制中心。" }
    }
    if ($null -eq $cfg.multiplayerModSize -or [long]$cfg.multiplayerModSize -le 0 -or
        -not $cfg.multiplayerModSha256 -or -not ($cfg.multiplayerModSha256 -match '^[0-9a-fA-F]{64}$')) {
        return @{ ok = $false; message = "update_source.json 缺少必填的联机包大小或 SHA-256 校验摘要，请重新下载最新版完整控制中心后再试。" }
    }

    # 1. Global scan for any WKMultiPlayerMod.dll (including hidden items; abort on enumeration error)
    $existingDlls = @()
    if (Test-Path -LiteralPath $plugRoot) {
        try {
            $existingDlls = @(Get-ChildItem -LiteralPath $plugRoot -Recurse -Force -Filter "WKMultiPlayerMod.dll" -ErrorAction Stop)
        } catch {
            return @{ ok = $false; message = "无法完整枚举 BepInEx\plugins 目录（$($_.Exception.Message)），为防误删已停止自动安装。" }
        }
        if ($existingDlls.Count -gt 1) {
            $paths = ($existingDlls | ForEach-Object { $_.FullName }) -join "；"
            return @{ ok = $false; message = "检测到游戏目录中已存在 $($existingDlls.Count) 份联机 Mod（$paths），请先手动清理重复副本后再安装。" }
        }
        if ($existingDlls.Count -eq 1) {
            $existingDir = Split-Path -Parent $existingDlls[0].FullName
            $existingNorm = [System.IO.Path]::GetFullPath($existingDir).TrimEnd('\')
            if (-not $existingNorm.Equals($expectedNorm, [System.StringComparison]::OrdinalIgnoreCase)) {
                return @{
                    ok      = $false
                    message = "检测到联机 Mod 安装在非本工具专属目录（$($existingDlls[0].FullName)）。为防止误删同目录下的其他插件或汉化，已拦截自动替换；请先手动移走或整理到专属目录后再点安装。"
                }
            }
        }
    }

    # 2. Independent content ownership check whenever the dedicated folder exists (even if main DLL is missing!)
    if (Test-Path -LiteralPath $expectedDst) {
        $allEntries = @()
        try {
            $allEntries = @(Get-ChildItem -LiteralPath $expectedDst -Recurse -Force -ErrorAction Stop)
        } catch {
            return @{ ok = $false; message = "无法完整枚举联机 Mod 专属目录（$($_.Exception.Message)），为防误删已停止自动覆盖。" }
        }
        if ($allEntries.Count -gt 0) {
            $mainInDst = @($allEntries | Where-Object { -not $_.PSIsContainer -and $_.Name.Equals("WKMultiPlayerMod.dll", [System.StringComparison]::OrdinalIgnoreCase) })
            if ($mainInDst.Count -eq 0) {
                return @{
                    ok      = $false
                    message = "联机 Mod 专属目录非空但缺少主程序 WKMultiPlayerMod.dll，可能包含残缺文件或用户自存内容；为防误删已拦截自动覆盖，请先手动检查该目录：$expectedDst"
                }
            }
            $allowedMpDlls = @("WKMultiPlayerMod.dll", "WKMultiPlayerMod.Shared.dll")
            $unknownDlls = @($allEntries | Where-Object { -not $_.PSIsContainer -and $_.Extension.Equals(".dll", [System.StringComparison]::OrdinalIgnoreCase) -and ($_.Name -notin $allowedMpDlls) })
            if ($unknownDlls.Count -gt 0) {
                $uNames = ($unknownDlls | ForEach-Object { $_.Name }) -join ", "
                return @{
                    ok      = $false
                    message = "检测到联机 Mod 专属目录中混有未知 DLL（含隐藏项检查：$uNames），为避免误删已拦截整体替换，请手动检查该目录。"
                }
            }
            $em = Read-JsonFileSafe (Join-Path $expectedDst "manifest.json")
            if (-not $em -or -not $em.version_number -or -not (Try-ParseVersion $em.version_number)) {
                return @{
                    ok      = $false
                    message = "无法确认专属目录内已有联机 Mod 的版本号（manifest.json 缺失或损坏），为防止意外降级已停止自动覆盖，请先手动备份/移走该目录后再安装。"
                }
            }
            $cmp = Compare-SemVer $targetVer $em.version_number
            if ($null -ne $cmp -and $cmp -lt 0) {
                return @{ ok = $false; message = "已阻止降级：当前已安装更高版本联机 Mod v$($em.version_number)，配置目标版本为 v$targetVer。" }
            }
        }
    }

    return @{ ok = $true; dst = $expectedDst; targetVer = $targetVer }
}

function Invoke-InstallMP {
    $gameDir = Find-GameDir
    if (-not (Test-ValidGameDir $gameDir)) {
        return @{ ok = $false; message = "未检测到游戏目录。" }
    }
    return (Invoke-WithGameLock $gameDir {
        if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
            return @{ ok = $false; message = "请先退出游戏再安装联机 Mod。" }
        }

        $bepPre = Get-BepInExState $gameDir
        if ($bepPre.state -ne "ready" -and $bepPre.state -ne "missing") {
            return @{ ok = $false; message = $bepPre.message }
        }

        $cfg = Get-MpTarget
        $guard = Test-MpInstallTargetSafe $gameDir $cfg
        if (-not $guard.ok) {
            return @{ ok = $false; message = $guard.message }
        }

        $dst = $guard.dst
        $targetVer = $guard.targetVer
        $guid = [System.Guid]::NewGuid().ToString("N")
        $tmpZip = Join-Path $env:TEMP "wk_smp_$guid.zip"
        $stageDir = Join-Path $env:TEMP "wk_smp_stage_$guid"
        $backupDir = Join-Path $env:TEMP "wk_smp_backup_$guid"
        $hadExistingDir = Test-Path -LiteralPath $dst
        $logs = @()
        $switched = $false
        $keepBackup = $false

        try {
            Invoke-WebRequest -Uri $cfg.multiplayerModUrl -OutFile $tmpZip -UseBasicParsing -TimeoutSec 30
            if (-not (Test-Path -LiteralPath $tmpZip)) { throw "联机 Mod 下载失败。" }
            $zipLen = (Get-Item -LiteralPath $tmpZip).Length
            if ($zipLen -ne [long]$cfg.multiplayerModSize) {
                throw "联机 Mod 压缩包大小不匹配（预期 $($cfg.multiplayerModSize) B，实际 $zipLen B），已中止安装。"
            }
            $actualSha = Get-FileSha256 $tmpZip
            if ($actualSha -ne $cfg.multiplayerModSha256.ToUpper()) {
                throw "联机 Mod 压缩包 SHA-256 校验不匹配，已中止安装。"
            }
            $logs += "联机 Mod 压缩包大小与 SHA-256 校验通过"

            New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
            Expand-Archive -LiteralPath $tmpZip -DestinationPath $stageDir -Force
            $package = Read-JsonFileSafe (Join-Path $stageDir "manifest.json")
            if ($package.name -cne "Simple_Multi_Player" -or $package.version_number -cne $targetVer) {
                throw "联机包名称或版本与目标不符，已保留原文件。"
            }
            foreach ($name in @("WKMultiPlayerMod.dll", "WKMultiPlayerMod.Shared.dll")) {
                if (-not (Test-Path -LiteralPath (Join-Path $stageDir $name) -PathType Leaf)) {
                    throw "联机包缺少 $name，已保留原文件。"
                }
            }

            if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
                throw "安装前检测到游戏已启动，已中止写入。"
            }

            $logs += (Ensure-BepInEx $gameDir)

            $recheck = Test-MpInstallTargetSafe $gameDir $cfg
            if (-not $recheck.ok) { throw $recheck.message }

            if ($hadExistingDir) {
                Copy-Item -LiteralPath $dst -Destination $backupDir -Recurse -Force
            }
            $switched = $true
            if (Test-Path -LiteralPath $dst) {
                Remove-Item -LiteralPath $dst -Recurse -Force
            }
            New-Item -ItemType Directory -Force -Path $dst | Out-Null
            Copy-Item -Path (Join-Path $stageDir "*") -Destination $dst -Recurse -Force

            foreach ($file in Get-ChildItem -LiteralPath $stageDir -File -Recurse -Force) {
                $rel = $file.FullName.Substring($stageDir.Length + 1)
                if ((Get-FileSha256 (Join-Path $dst $rel)) -ne (Get-FileSha256 $file.FullName)) {
                    throw "联机包写入后校验失败（$rel）"
                }
            }

            $logs += "已校验并安装 Simple Multi Player v$targetVer"
            return @{ ok = $true; logs = $logs; message = "联机 Mod (v$targetVer) 已校验并安装完成。" }
        } catch {
            $origErr = $_.Exception.Message
            if ($switched) {
                if ($hadExistingDir -and (Test-Path -LiteralPath $backupDir)) {
                    try {
                        if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Recurse -Force }
                        Copy-Item -LiteralPath $backupDir -Destination $dst -Recurse -Force
                        throw "$origErr（已自动回滚恢复旧版联机 Mod）"
                    } catch {
                        $rbErr = $_.Exception.Message
                        if ($rbErr -like "*已自动回滚恢复旧版联机 Mod*") { throw }
                        $keepBackup = $true
                        throw "$origErr；回滚联机 Mod 失败（$rbErr），已保留原备份于：$backupDir"
                    }
                } else {
                    Remove-Item -LiteralPath $dst -Recurse -Force -ErrorAction SilentlyContinue
                    if (Test-Path -LiteralPath $dst) {
                        throw "$origErr（首次安装失败，目录未能自动清理，请手动检查：$dst）"
                    }
                    throw "$origErr（首次安装失败，已确认清理本次写入残留）"
                }
            }
            throw
        } finally {
            Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
            if (-not $keepBackup -and (Test-Path -LiteralPath $backupDir)) {
                Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    })
}

function Move-ToQuarantine($gameDir, [string]$category, [string[]]$relPaths) {
    $ts = (Get-Date).ToString("yyyyMMdd_HHmmss")
    $shortId = [System.Guid]::NewGuid().ToString("N").Substring(0, 6)
    $qRoot = Join-Path $gameDir "_WhiteKnuckleCN_Backup\${category}_${ts}_${shortId}"
    $moved = @()
    try {
        foreach ($rel in $relPaths) {
            $src = Join-Path $gameDir $rel
            if (Test-Path -LiteralPath $src) {
                $dst = Join-Path $qRoot $rel
                $dstParent = Split-Path -Parent $dst
                if (-not (Test-Path -LiteralPath $dstParent)) {
                    New-Item -ItemType Directory -Force -Path $dstParent | Out-Null
                }
                Move-Item -LiteralPath $src -Destination $dst -Force
                $moved += $rel
            }
        }
    } catch {
        $already = if ($moved.Count -gt 0) { "（此前已移入备份目录 $qRoot 的项目：" + ($moved -join ", ") + "）" } else { "" }
        throw "移动项目失败：$($_.Exception.Message)$already"
    }
    return @{ moved = @($moved); backupDir = $qRoot }
}

function Invoke-CleanConflicts {
    $gameDir = Find-GameDir
    if (-not (Test-ValidGameDir $gameDir)) { return @{ ok = $false; message = "未检测到游戏目录。" } }
    return (Invoke-WithGameLock $gameDir {
        if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
            return @{ ok = $false; message = "请先退出游戏再清理冲突文件。" }
        }
        $targets = @(Get-ConflictItems $gameDir)
        if ($targets.Count -eq 0) {
            return @{ ok = $true; removed = @(); message = "目录很干净，没有发现已知冲突文件。" }
        }
        $res = Move-ToQuarantine $gameDir "conflicts" $targets
        return @{
            ok        = $true
            removed   = @($res.moved)
            backupDir = $res.backupDir
            message   = "已将 $($res.moved.Count) 项冲突文件移入可恢复备份目录（不直接删除，未触碰 Mods/UserData）：" + ($res.moved -join ", ") + "。备份位置：$($res.backupDir)"
        }
    })
}

function Invoke-Uninstall([bool]$removeAll) {
    $gameDir = Find-GameDir
    if (-not (Test-ValidGameDir $gameDir)) { return @{ ok = $false; message = "未检测到游戏目录。" } }
    return (Invoke-WithGameLock $gameDir {
        if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
            return @{ ok = $false; message = "请先退出游戏再执行卸载。" }
        }
        if ($removeAll) {
            $others = @(Get-ThirdPartyBepInExPlugins $gameDir)
            if ($others.Count -gt 0) {
                return @{
                    ok      = $false
                    message = "检测到 BepInEx\plugins 中存在其他非本工具管理的 Mod（" + ($others -join ", ") + "），为避免误删已拦截整体移除。请先使用「仅卸载汉化」或手动处理其他 Mod 后再试。"
                }
            }
            $res = Move-ToQuarantine $gameDir "uninstall_all" @("BepInEx", "winhttp.dll", "doorstop_config.ini", ".doorstop_version")
            if ($res.moved.Count -eq 0) {
                return @{ ok = $true; message = "游戏目录中未检测到 BepInEx 或本工具文件。" }
            }
            return @{
                ok      = $true
                message = "已将 BepInEx、汉化与本工具安装的联机 Mod 移入可恢复备份目录：$($res.backupDir)（如需彻底释放空间可手动删除该备份目录）。"
            }
        } else {
            $res = Move-ToQuarantine $gameDir "uninstall_cn" @("BepInEx\plugins\WhiteKnuckleCN")
            if ($res.moved.Count -eq 0) {
                return @{ ok = $true; message = "当前未安装中文汉化插件。" }
            }
            return @{
                ok      = $true
                message = "已卸载中文汉化插件并备份至 $($res.backupDir)（BepInEx 与其他 Mod 保持完好）。"
            }
        }
    })
}

function Read-CaseSensitiveDict($path) {
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $raw = Decode-Utf8Strict $bytes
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
    $uiPath = ""
    if (-not [string]::IsNullOrWhiteSpace($gameDir)) {
        $cand = Join-Path $gameDir "BepInEx\plugins\WhiteKnuckleCN\zh_ui.json"
        if (Test-Path -LiteralPath $cand) { $uiPath = $cand }
    }
    if (-not $uiPath) {
        $cand2 = Join-Path $RootDir "payload\WhiteKnuckleCN\zh_ui.json"
        if (Test-Path -LiteralPath $cand2) { $uiPath = $cand2 }
    }
    if (-not $uiPath) { return @{ ok = $false; items = @(); message = "未找到 zh_ui.json" } }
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
    return @{ ok = $true; items = @($hits); file = $uiPath }
}

function Invoke-EditDict($key, $newVal) {
    if ([string]::IsNullOrEmpty($key)) { return @{ ok = $false; message = "词条 Key 不能为空。" } }
    $gameDir = Find-GameDir
    if (-not (Test-ValidGameDir $gameDir)) {
        return @{ ok = $false; message = "未检测到游戏目录，无法写入词库（请先安装汉化）。" }
    }
    return (Invoke-WithGameLock $gameDir {
        $target = Join-Path $gameDir "BepInEx\plugins\WhiteKnuckleCN\zh_ui.json"
        if (-not (Test-Path -LiteralPath $target)) {
            return @{ ok = $false; message = "游戏目录中未找到 zh_ui.json，请先安装汉化。" }
        }
        $dict = Read-CaseSensitiveDict $target
        $dict[$key] = ($newVal -replace "`r`n", "`n" -replace "`r", "`n")
        Write-CaseSensitiveDict $target $dict
        return @{ ok = $true; message = "已保存到游戏目录词库（未改动离线内置包；注意下次在线更新汉化时官方词库会覆盖，自定义修改建议备份）。重启游戏后生效。" }
    })
}

# === CLI one-click update mode ===
if ($CliUpdateOnly) {
    Write-Host "====================================================="
    Write-Host "  White Knuckle 简体中文汉化 - 一键更新程序"
    Write-Host "====================================================="
    try {
        $st = Get-StatusObj
        Write-Host "游戏目录: $($st.gameDir)"
        Write-Host "当前版本: $($st.cnVersion)"
        $res = Invoke-InstallOrUpdateCN $true $false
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
    $msg = $_.Exception.Message
    if ($msg -match 'conflicts|already|占用|使用') {
        Write-Host "端口 $Port 已被占用，已有控制中心在运行。"
        exit 0
    } else {
        Write-Host "启动本地服务失败：$msg" -ForegroundColor Red
        exit 1
    }
}

Write-Host "WhiteKnuckle 汉化控制中心已启动: $prefix"
Write-Host "关闭此窗口即可停止本地服务。"

function Send-Response($ctx, [string]$body, [string]$contentType = "application/json; charset=utf-8", [int]$code = 200) {
    $bytes = $Utf8NoBom.GetBytes($body)
    $ctx.Response.StatusCode = $code
    $ctx.Response.ContentType = $contentType
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.Headers.Add("Cache-Control", "no-store")
    $ctx.Response.Headers.Add("X-Content-Type-Options", "nosniff")
    $ctx.Response.Headers.Add("X-Frame-Options", "DENY")
    if ($contentType -like "text/html*") {
        $ctx.Response.Headers.Add("Content-Security-Policy", "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'")
    }
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $ctx.Response.OutputStream.Close()
}

function Assert-AuthorizedPost($req) {
    $tok = $req.Headers["X-Auth-Token"]
    if ($tok -ne $script:AuthToken) {
        return "未通过本地会话令牌验证，请刷新控制中心页面后重试。"
    }
    $origin = $req.Headers["Origin"]
    if ($origin -and $origin -ne "http://127.0.0.1:$Port" -and $origin -ne "http://localhost:$Port") {
        return "非法请求来源：$origin"
    }
    if ($req.ContentLength64 -gt 1048576) {
        return "请求体过大，已拒绝。"
    }
    return $null
}

function Read-BodyLimited($req) {
    $maxBytes = 1048576
    $ms = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 8192
    $total = 0
    try {
        while (($read = $req.InputStream.Read($buf, 0, $buf.Length)) -gt 0) {
            $total += $read
            if ($total -gt $maxBytes) { throw "请求体超过 1 MB 上限" }
            $ms.Write($buf, 0, $read)
        }
        if ($total -eq 0) { return "" }
        return (Decode-Utf8Strict $ms.ToArray())
    } finally {
        $ms.Dispose()
    }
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
                $html = $html.Replace("__WK_AUTH_TOKEN__", $script:AuthToken)
                Send-Response $ctx $html "text/html; charset=utf-8" 200
            }
            elseif ($path -eq "/api/status") {
                Send-Response $ctx ((Get-StatusObj) | ConvertTo-Json -Depth 6)
            }
            elseif ($path -eq "/api/check-update") {
                $script:ResolvedRef = $null
                $script:RefAttempted = $false
                $check = Invoke-CheckUpdate
                try {
                    $target = (Get-MpTarget -Refresh).multiplayerModVersion
                    $check.mpTarget = $target
                    $installed = Get-StatusObj
                    $check.mpUpdate = $installed.mpInstalled -and (Compare-SemVer $target $installed.mpVersion) -gt 0
                } catch {
                    $check.mpError = $_.Exception.Message
                }
                Send-Response $ctx ($check | ConvertTo-Json -Depth 6)
            }
            elseif ($path -eq "/api/search-dict") {
                $q = "" + $req.QueryString["q"]
                Send-Response $ctx ((Invoke-SearchDict $q) | ConvertTo-Json -Depth 6)
            }
            elseif ($req.HttpMethod -eq "POST") {
                $authErr = Assert-AuthorizedPost $req
                if ($authErr) {
                    Send-Response $ctx ((@{ ok = $false; message = $authErr }) | ConvertTo-Json -Depth 4) "application/json; charset=utf-8" 403
                    continue
                }
                if ($path -eq "/api/update-cn") {
                    $body = Read-BodyLimited $req
                    $preferRemote = $true
                    $allowDowngrade = $false
                    if ($body) {
                        $jb = Parse-JsonStrict $body
                        $preferRemote = To-StrictBool $jb.preferRemote $true
                        $allowDowngrade = To-StrictBool $jb.allowDowngrade $false
                    }
                    Send-Response $ctx ((Invoke-InstallOrUpdateCN $preferRemote $allowDowngrade) | ConvertTo-Json -Depth 6)
                }
                elseif ($path -eq "/api/install-mp") {
                    Send-Response $ctx ((Invoke-InstallMP) | ConvertTo-Json -Depth 6)
                }
                elseif ($path -eq "/api/clean-conflicts") {
                    Send-Response $ctx ((Invoke-CleanConflicts) | ConvertTo-Json -Depth 6)
                }
                elseif ($path -eq "/api/uninstall-cn") {
                    Send-Response $ctx ((Invoke-Uninstall $false) | ConvertTo-Json -Depth 6)
                }
                elseif ($path -eq "/api/uninstall-all") {
                    Send-Response $ctx ((Invoke-Uninstall $true) | ConvertTo-Json -Depth 6)
                }
                elseif ($path -eq "/api/set-game-dir") {
                    $jb = Parse-JsonStrict (Read-BodyLimited $req)
                    if ($jb.gameDir -and (Test-ValidGameDir $jb.gameDir)) {
                        Write-JsonFile $StateFile @{ gameDir = $jb.gameDir.Trim() }
                        Send-Response $ctx ((@{ ok = $true; message = "游戏目录已更新为：$($jb.gameDir.Trim())" }) | ConvertTo-Json -Depth 4)
                    } else {
                        Send-Response $ctx ((@{ ok = $false; message = "该路径下未找到 White Knuckle.exe，请检查路径。" }) | ConvertTo-Json -Depth 4)
                    }
                }
                elseif ($path -eq "/api/set-repo") {
                    $jb = Parse-JsonStrict (Read-BodyLimited $req)
                    $repoVal = if ($jb.repo) { $jb.repo.Trim() } else { "" }
                    if (-not (Test-ValidRepoSlug $repoVal)) {
                        Send-Response $ctx ((@{ ok = $false; message = "仓库格式无效，请输入形如 owner/repo 的合法 GitHub 仓库名。" }) | ConvertTo-Json -Depth 4)
                    } else {
                        $cfg = Get-UpdateConfig
                        $cfg.repo = $repoVal
                        Write-JsonFile (Join-Path $RootDir "update_source.json") $cfg
                        $script:ResolvedRef = $null
                        $script:RefAttempted = $false
                        $script:WorkingMirrorTpl = $null
                        Send-Response $ctx ((@{ ok = $true; message = "更新仓库已保存为：$($cfg.repo)" }) | ConvertTo-Json -Depth 4)
                    }
                }
                elseif ($path -eq "/api/edit-dict") {
                    $jb = Parse-JsonStrict (Read-BodyLimited $req)
                    Send-Response $ctx ((Invoke-EditDict $jb.key $jb.value) | ConvertTo-Json -Depth 4)
                }
                elseif ($path -eq "/api/shutdown") {
                    Send-Response $ctx ((@{ ok = $true; message = "本地控制中心服务已关闭，可直接关闭此网页标签。" }) | ConvertTo-Json -Depth 4)
                    break
                }
                else {
                    Send-Response $ctx '{"ok":false,"message":"Not Found"}' "application/json; charset=utf-8" 404
                }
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
