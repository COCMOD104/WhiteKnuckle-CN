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

# Generate per-session random auth token for local Web API write protection
$rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
$tokenBytes = New-Object byte[] 16
$rng.GetBytes($tokenBytes)
$rng.Dispose()
$script:AuthToken = ([System.BitConverter]::ToString($tokenBytes) -replace '-', '').ToLower()

function Decode-Utf8Text([byte[]]$bytes) {
    if (-not $bytes -or $bytes.Length -eq 0) { return "" }
    $txt = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($txt.Length -gt 0 -and [int]$txt[0] -eq 0xFEFF) {
        $txt = $txt.Substring(1)
    }
    return $txt
}

function Parse-JsonStrict([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "JSON 内容为空" }
    if ([int]$raw[0] -eq 0xFEFF) { $raw = $raw.Substring(1) }
    return ($raw | ConvertFrom-Json)
}

function Read-JsonFile($path) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $null }
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $raw = Decode-Utf8Text $bytes
    return (Parse-JsonStrict $raw)
}

function Test-JsonFileSyntax($path) {
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $raw = Decode-Utf8Text $bytes
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "JSON 文件为空：$path" }
    $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $ser.MaxJsonLength = 67108864
    $name = [System.IO.Path]::GetFileName($path).ToLower()
    if ($name -eq 'zh_ui.json' -or $name -eq 'zh_lore.json') {
        $null = $ser.Deserialize($raw, [System.Collections.Generic.Dictionary[string, string]])
    } elseif ($name -eq 'zh_loc.json') {
        $null = $ser.Deserialize($raw, [System.Collections.Generic.Dictionary[string, System.Collections.Generic.Dictionary[string, string]]])
    } else {
        $null = $ser.DeserializeObject($raw)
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
    # Returns: 1 if A > B, -1 if A < B, 0 if equal, $null if either unparseable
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

function Find-GameDir {
    $st = Read-JsonFile $StateFile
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
    return (Read-JsonFile (Join-Path $RootDir "update_source.json"))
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
        $req.UserAgent = "WhiteKnuckleCN-Manager/1.1"
        $req.Timeout = 3000
        $resp = $req.GetResponse()
        $ms = New-Object System.IO.MemoryStream
        $resp.GetResponseStream().CopyTo($ms)
        $resp.Close()
        $obj = Parse-JsonStrict (Decode-Utf8Text $ms.ToArray())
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
            $req.UserAgent = "WhiteKnuckleCN-Manager/1.1"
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
    if (-not $m.files -or $m.files.Count -eq 0) { throw "manifest.json 缺少 files 清单" }
    $allowedNames = @('WhiteKnuckleCN.dll', 'zh_ui.json', 'zh_loc.json', 'zh_lore.json', 'zh_regex.json')
    foreach ($f in $m.files) {
        if (-not $f.name -or ($f.name -notin $allowedNames)) {
            throw "manifest.json 包含未授权文件名：$($f.name)"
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
    return $true
}

function Get-ConflictItems($gameDir) {
    # Only flag known conflicting loaders/auto-translators; NEVER auto-delete user's Mods/UserData/UserLibs
    $items = @()
    if (-not $gameDir -or -not (Test-Path -LiteralPath $gameDir)) { return $items }
    foreach ($c in @("version.dll", "MelonLoader", "AutoTranslator", "BepInEx\plugins\XUnity.AutoTranslator")) {
        $p = Join-Path $gameDir $c
        if (Test-Path -LiteralPath $p) { $items += $c }
    }
    return $items
}

function Get-ThirdPartyBepInExPlugins($gameDir) {
    $others = @()
    $plugRoot = Join-Path $gameDir "BepInEx\plugins"
    if (-not (Test-Path -LiteralPath $plugRoot)) { return $others }
    $managed = @("WhiteKnuckleCN", "WK_Simple_Multi-Simple_Multi_Player")
    foreach ($item in (Get-ChildItem -LiteralPath $plugRoot -ErrorAction SilentlyContinue)) {
        if ($item.Name -notin $managed) {
            $others += $item.Name
        }
    }
    return $others
}

function Get-StatusObj {
    $gameDir = Find-GameDir
    $gameFound = Test-ValidGameDir $gameDir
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
    $otherPlugins = @()

    if ($gameFound) {
        $bepInstalled = (Test-Path -LiteralPath (Join-Path $gameDir "winhttp.dll")) -and (Test-Path -LiteralPath (Join-Path $gameDir "BepInEx\core\BepInEx.dll"))
        $cnDir = Join-Path $gameDir "BepInEx\plugins\WhiteKnuckleCN"
        if (Test-Path -LiteralPath (Join-Path $cnDir "WhiteKnuckleCN.dll")) {
            $cnInstalled = $true
            $verFile = Read-JsonFile (Join-Path $cnDir "version.json")
            if ($verFile -and $verFile.version) {
                $cnVersion = $verFile.version
            } else {
                $cnVersion = "已安装 (未知小版本)"
            }
            if (Test-Path -LiteralPath (Join-Path $cnDir "font.ttf")) {
                $fontMode = "自定义字体 (font.ttf)"
            }
        }
        $plugRoot = Join-Path $gameDir "BepInEx\plugins"
        if (Test-Path -LiteralPath $plugRoot) {
            $mpDirs = Get-ChildItem -LiteralPath $plugRoot -Recurse -Filter "WKMultiPlayerMod.dll" -ErrorAction SilentlyContinue
            if ($mpDirs) {
                $mpInstalled = $true
                $mpFolder = Split-Path -Parent $mpDirs[0].FullName
                $mjson = Read-JsonFile (Join-Path $mpFolder "manifest.json")
                $mpVersion = if ($mjson -and $mjson.version_number) { $mjson.version_number } else { "已安装" }
            }
        }
        $conflicts = Get-ConflictItems $gameDir
        $otherPlugins = Get-ThirdPartyBepInExPlugins $gameDir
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
        conflicts        = $conflicts
        otherPlugins     = $otherPlugins
        bundledVersion   = if ($localManifest) { $localManifest.version } else { "未知" }
        bundledChangelog = if ($localManifest) { $localManifest.changelog } else { @() }
        bundledHistory   = if ($localManifest -and $localManifest.history) { $localManifest.history } else { @() }
        remoteConfigured = (Is-RemoteConfigured $cfg)
        remoteRepo       = if ($cfg -and (Test-ValidRepoSlug $cfg.repo)) { $cfg.repo } else { "" }
        remoteBranch     = if ($cfg -and $cfg.branch) { $cfg.branch } else { "main" }
    }
}

function Invoke-CheckUpdate {
    $cfg = Get-UpdateConfig
    $localManifest = Read-JsonFile (Join-Path $RootDir "manifest.json")
    $st = Get-StatusObj
    if (-not (Is-RemoteConfigured $cfg)) {
        $cmp = Compare-SemVer $localManifest.version $st.cnVersion
        $hasUpd = (-not $st.cnInstalled) -or ($null -eq $cmp) -or ($cmp -gt 0)
        return @{
            ok        = $true
            source    = "local"
            latest    = $localManifest.version
            current   = $st.cnVersion
            hasUpdate = $hasUpd
            updatedAt = $localManifest.updatedAt
            changelog = $localManifest.changelog
            history   = if ($localManifest.history) { $localManifest.history } else { @() }
            message   = "尚未配置 GitHub 远端仓库，当前对比本地内置包 v$($localManifest.version)。"
        }
    }
    $res = Fetch-RemoteBytes "manifest.json" {
        param($b)
        try {
            $m = Parse-JsonStrict (Decode-Utf8Text $b)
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
            history   = if ($localManifest -and $localManifest.history) { $localManifest.history } else { @() }
            message   = "无法连接 GitHub 及国内镜像线路（或远端清单校验未通过），可先使用本地离线包。"
        }
    }
    $remote = Parse-JsonStrict (Decode-Utf8Text $res.bytes)
    $cmp = Compare-SemVer $remote.version $st.cnVersion
    $hasUpd = (-not $st.cnInstalled) -or ($null -eq $cmp) -or ($cmp -gt 0)
    $msg = if (-not $st.cnInstalled) {
        "尚未安装汉化，云端最新为 v$($remote.version)（$($remote.updatedAt)）"
    } elseif ($null -ne $cmp -and $cmp -gt 0) {
        "发现新版 v$($remote.version)（$($remote.updatedAt)）"
    } elseif ($null -ne $cmp -and $cmp -lt 0) {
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
        changelog = $remote.changelog
        history   = if ($remote.history) { $remote.history } else { @() }
        message   = $msg
    }
}

function Ensure-BepInEx($gameDir) {
    $bepCore = Join-Path $gameDir "BepInEx\core\BepInEx.dll"
    $winhttp = Join-Path $gameDir "winhttp.dll"
    if ((Test-Path -LiteralPath $bepCore) -and (Test-Path -LiteralPath $winhttp)) { return "BepInEx 已就绪" }
    $localBase = Join-Path $RootDir "payload\bepinex_base"
    if (Test-Path -LiteralPath $localBase) {
        Copy-Item -Path (Join-Path $localBase "*") -Destination $gameDir -Recurse -Force
        return "已自动安装内置 BepInEx 5.4.23.6"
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
        Copy-Item -Path (Join-Path $stageBep "*") -Destination $gameDir -Recurse -Force
        return "已在线安装 BepInEx 5.4.23.6"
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
                $m = Parse-JsonStrict (Decode-Utf8Text $b)
                return (Validate-ManifestObj $m)
            } catch { return $false }
        }
        if ($mRes) {
            $manifest = Parse-JsonStrict (Decode-Utf8Text $mRes.bytes)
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

    # Anti-downgrade check when falling back to an older offline bundle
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

    # Stage & verify ALL payload files before touching the game directory
    $guid = [System.Guid]::NewGuid().ToString("N")
    $stageDir = Join-Path $env:TEMP "wkcn_stage_$guid"
    $backupDir = Join-Path $env:TEMP "wkcn_backup_$guid"
    $targetDir = Join-Path $gameDir "BepInEx\plugins\WhiteKnuckleCN"
    $switched = $false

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
                # Ensure JSON syntax is valid before swap (case-sensitive safe)
                Test-JsonFileSyntax $stageFile
            }
            $logs += "校验通过 $($f.name) ($([Math]::Round($actualSize / 1KB, 1)) KB)"
        }

        # Re-check game process right before touching game files
        if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
            throw "更新准备完成前检测到游戏已启动，已中止写入。"
        }

        $logs += (Ensure-BepInEx $gameDir)

        # Backup current plugin dir for rollback
        if (Test-Path -LiteralPath $targetDir) {
            Copy-Item -LiteralPath $targetDir -Destination $backupDir -Recurse -Force
        } else {
            New-Item -ItemType Directory -Force -Path $targetDir | Out-Null
        }

        $switched = $true
        foreach ($f in $manifest.files) {
            Copy-Item -LiteralPath (Join-Path $stageDir $f.name) -Destination (Join-Path $targetDir $f.name) -Force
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
        if ($switched -and (Test-Path -LiteralPath $backupDir)) {
            try {
                if (Test-Path -LiteralPath $targetDir) {
                    Remove-Item -LiteralPath $targetDir -Recurse -Force -ErrorAction SilentlyContinue
                }
                Copy-Item -LiteralPath $backupDir -Destination $targetDir -Recurse -Force
                $logs += "写入失败，已自动回滚至更新前的备份版本。"
            } catch {
                $logs += "回滚失败，备份留存在：$backupDir"
            }
        }
        throw
    } finally {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $backupDir) {
            Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-InstallMP {
    $gameDir = Find-GameDir
    if (-not (Test-ValidGameDir $gameDir)) {
        return @{ ok = $false; message = "未检测到游戏目录。" }
    }
    if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
        return @{ ok = $false; message = "请先退出游戏再安装联机 Mod。" }
    }

    $cfg = Get-UpdateConfig
    $dst = Join-Path $gameDir "BepInEx\plugins\WK_Simple_Multi-Simple_Multi_Player"
    $guid = [System.Guid]::NewGuid().ToString("N")
    $tmpZip = Join-Path $env:TEMP "wk_smp_$guid.zip"
    $stageDir = Join-Path $env:TEMP "wk_smp_stage_$guid"
    $backupDir = Join-Path $env:TEMP "wk_smp_backup_$guid"
    $logs = @()
    $switched = $false

    try {
        Invoke-WebRequest -Uri $cfg.multiplayerModUrl -OutFile $tmpZip -UseBasicParsing -TimeoutSec 30
        if (-not (Test-Path -LiteralPath $tmpZip) -or (Get-Item -LiteralPath $tmpZip).Length -lt 10000) {
            throw "联机 Mod 下载文件异常，已中止安装。"
        }
        New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
        Expand-Archive -LiteralPath $tmpZip -DestinationPath $stageDir -Force
        $dllHit = Get-ChildItem -LiteralPath $stageDir -Recurse -Filter "WKMultiPlayerMod.dll" -ErrorAction SilentlyContinue
        if (-not $dllHit) {
            throw "压缩包中未检测到 WKMultiPlayerMod.dll，已中止安装，原联机 Mod 未改动。"
        }

        if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
            throw "安装前检测到游戏已启动，已中止写入。"
        }

        $logs += (Ensure-BepInEx $gameDir)

        if (Test-Path -LiteralPath $dst) {
            Copy-Item -LiteralPath $dst -Destination $backupDir -Recurse -Force
        }
        $switched = $true
        if (Test-Path -LiteralPath $dst) {
            Remove-Item -LiteralPath $dst -Recurse -Force
        }
        New-Item -ItemType Directory -Force -Path $dst | Out-Null
        Copy-Item -Path (Join-Path $stageDir "*") -Destination $dst -Recurse -Force

        $logs += "已校验并安装 Simple Multi Player v$($cfg.multiplayerModVersion)"
        return @{ ok = $true; logs = $logs; message = "联机 Mod (v$($cfg.multiplayerModVersion)) 已安装完成。" }
    } catch {
        if ($switched -and (Test-Path -LiteralPath $backupDir)) {
            try {
                if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Recurse -Force -ErrorAction SilentlyContinue }
                Copy-Item -LiteralPath $backupDir -Destination $dst -Recurse -Force
            } catch {}
        }
        throw
    } finally {
        Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Move-ToQuarantine($gameDir, [string]$category, [string[]]$relPaths) {
    $ts = (Get-Date).ToString("yyyyMMdd_HHmmss")
    $qRoot = Join-Path $gameDir "_WhiteKnuckleCN_Backup\${category}_${ts}"
    $moved = @()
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
    return @{ moved = $moved; backupDir = $qRoot }
}

function Invoke-CleanConflicts {
    $gameDir = Find-GameDir
    if (-not (Test-ValidGameDir $gameDir)) { return @{ ok = $false; message = "未检测到游戏目录。" } }
    if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
        return @{ ok = $false; message = "请先退出游戏再清理冲突文件。" }
    }
    $targets = Get-ConflictItems $gameDir
    if ($targets.Count -eq 0) {
        return @{ ok = $true; removed = @(); message = "目录很干净，没有发现已知冲突文件。" }
    }
    $res = Move-ToQuarantine $gameDir "conflicts" $targets
    return @{
        ok        = $true
        removed   = $res.moved
        backupDir = $res.backupDir
        message   = "已将 $($res.moved.Count) 项冲突文件移入可恢复备份目录（不直接删除，未触碰 Mods/UserData）：" + ($res.moved -join ", ") + "。备份位置：$($res.backupDir)"
    }
}

function Invoke-Uninstall([bool]$removeAll) {
    $gameDir = Find-GameDir
    if (-not (Test-ValidGameDir $gameDir)) { return @{ ok = $false; message = "未检测到游戏目录。" } }
    if (Get-Process -Name 'White Knuckle' -ErrorAction SilentlyContinue) {
        return @{ ok = $false; message = "请先退出游戏再执行卸载。" }
    }
    if ($removeAll) {
        $others = Get-ThirdPartyBepInExPlugins $gameDir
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
}

function Read-CaseSensitiveDict($path) {
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $raw = Decode-Utf8Text $bytes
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
    return @{ ok = $true; items = $hits; file = $uiPath }
}

function Invoke-EditDict($key, $newVal) {
    if ([string]::IsNullOrEmpty($key)) { return @{ ok = $false; message = "词条 Key 不能为空。" } }
    $gameDir = Find-GameDir
    if (-not (Test-ValidGameDir $gameDir)) {
        return @{ ok = $false; message = "未检测到游戏目录，无法写入词库（请先安装汉化）。" }
    }
    $target = Join-Path $gameDir "BepInEx\plugins\WhiteKnuckleCN\zh_ui.json"
    if (-not (Test-Path -LiteralPath $target)) {
        return @{ ok = $false; message = "游戏目录中未找到 zh_ui.json，请先安装汉化。" }
    }
    # Only modify the installed game dictionary; never mutate bundled payload/ (keeps offline manifest SHA-256 intact)
    $dict = Read-CaseSensitiveDict $target
    $dict[$key] = ($newVal -replace "`r`n", "`n" -replace "`r", "`n")
    Write-CaseSensitiveDict $target $dict
    return @{ ok = $true; message = "已保存到游戏目录词库（未改动离线内置包；注意下次在线更新汉化时官方词库会覆盖，自定义修改建议备份）。进游戏按 F9 热重载即可生效。" }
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
    if ($req.ContentLength64 -gt 1048576) { throw "请求体超过 1 MB 上限" }
    $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
    try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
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
                Send-Response $ctx ((Invoke-CheckUpdate) | ConvertTo-Json -Depth 6)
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
                        if ($null -ne $jb.preferRemote) { $preferRemote = [bool]$jb.preferRemote }
                        if ($null -ne $jb.allowDowngrade) { $allowDowngrade = [bool]$jb.allowDowngrade }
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
