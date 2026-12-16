param(
    [Parameter(Mandatory=$true)][string]$Version,
    [Parameter(Mandatory=$true)][string[]]$Note,
    [string]$GameVersion = "0.70k",
    [string]$SyncFromGameDir = ""
)

Add-Type -AssemblyName System.Web.Extensions
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Payload = Join-Path $Root 'payload\WhiteKnuckleCN'
$ManifestPath = Join-Path $Root 'manifest.json'
$ChangelogPath = Join-Path $Root 'CHANGELOG.md'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$Utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
$FileList = @('WhiteKnuckleCN.dll', 'zh_ui.json', 'zh_loc.json', 'zh_lore.json', 'zh_regex.json')

# 1. Pre-flight validation BEFORE touching any payload file
if ($Version -notmatch '^\d+\.\d+\.\d+(?:\.\d+)?$') {
    throw "版本号格式无效：$Version（应形如 1.0.24）"
}

$history = @()
if (Test-Path -LiteralPath $ManifestPath) {
    $oldBytes = [System.IO.File]::ReadAllBytes($ManifestPath)
    $oldStart = if ($oldBytes.Length -ge 3 -and $oldBytes[0] -eq 0xEF -and $oldBytes[1] -eq 0xBB -and $oldBytes[2] -eq 0xBF) { 3 } else { 0 }
    $oldRaw = $Utf8Strict.GetString($oldBytes, $oldStart, $oldBytes.Length - $oldStart)
    $old = $oldRaw | ConvertFrom-Json
    if ($old -and $old.history) {
        foreach ($h in $old.history) {
            if ($h.version -eq $Version) {
                throw "manifest.json 中已存在版本 v$Version，请更换新版本号以避免重复发版（未改动 payload）。"
            }
            $history += [ordered]@{
                version = $h.version
                date    = $h.date
                notes   = @($h.notes)
            }
        }
    }
}

$sourceDir = if ($SyncFromGameDir) { Join-Path $SyncFromGameDir 'BepInEx\plugins\WhiteKnuckleCN' } else { $Payload }
Write-Host "1. 前置检查全部 5 个必需文件与词库结构（源：$sourceDir）..."
$ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$ser.MaxJsonLength = 67108864
$timeout = [TimeSpan]::FromMilliseconds(150)

foreach ($f in $FileList) {
    $src = Join-Path $sourceDir $f
    if (-not (Test-Path -LiteralPath $src)) { throw "缺少必需发布文件：$src" }
    if ((Get-Item -LiteralPath $src).Length -le 0) { throw "发布文件为空：$src" }
    if ($f -like '*.json') {
        $bytes = [System.IO.File]::ReadAllBytes($src)
        $st = if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { 3 } else { 0 }
        $raw = $Utf8Strict.GetString($bytes, $st, $bytes.Length - $st)
        if ($f -eq 'zh_ui.json' -or $f -eq 'zh_lore.json') {
            $d = $ser.Deserialize($raw, [System.Collections.Generic.Dictionary[string, string]])
            if ($null -eq $d -or $d.Count -eq 0) { throw "$f 词库为空或结构无效" }
        } elseif ($f -eq 'zh_loc.json') {
            $d = $ser.Deserialize($raw, [System.Collections.Generic.Dictionary[string, System.Collections.Generic.Dictionary[string, string]]])
            if ($null -eq $d -or $d.Count -eq 0) { throw "$f 本地化分组为空" }
        } elseif ($f -eq 'zh_regex.json') {
            $arr = $ser.DeserializeObject($raw)
            if ($null -eq $arr -or -not ($arr -is [System.Array]) -or $arr.Length -eq 0) { throw "zh_regex.json 必须为非空数组" }
            for ($i = 0; $i -lt $arr.Length; $i++) {
                $it = $arr[$i]
                if (-not ($it -is [System.Collections.IDictionary]) -or -not $it.ContainsKey("pattern") -or -not $it.ContainsKey("replacement")) {
                    throw "zh_regex.json 第 $i 项结构无效"
                }
                $null = New-Object System.Text.RegularExpressions.Regex($it["pattern"], [System.Text.RegularExpressions.RegexOptions]::IgnoreCase, $timeout)
            }
        }
    }
}

if ($SyncFromGameDir) {
    Write-Host "2. 校验通过，同步文件到 payload/WhiteKnuckleCN ..."
    foreach ($f in $FileList) {
        Copy-Item -LiteralPath (Join-Path $sourceDir $f) -Destination (Join-Path $Payload $f) -Force
    }
}

Write-Host "3. 计算 SHA-256 并写入 manifest.json 与 CHANGELOG.md (v$Version) ..."
$files = @()
foreach ($f in $FileList) {
    $fp = Join-Path $Payload $f
    $files += [ordered]@{
        name   = $f
        path   = "payload/WhiteKnuckleCN/$f"
        size   = (Get-Item -LiteralPath $fp).Length
        sha256 = (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash.ToUpper()
    }
}

$today = (Get-Date).ToUniversalTime().AddHours(8).ToString('yyyy-MM-dd')
$newEntry = [ordered]@{
    version = $Version
    date    = $today
    notes   = @($Note)
}
$allHistory = @($newEntry) + $history

$manifest = [ordered]@{
    version     = $Version
    gameVersion = $GameVersion
    updatedAt   = $today
    changelog   = @($Note)
    files       = $files
    history     = $allHistory
}

$jsonOut = ($manifest | ConvertTo-Json -Depth 10) -replace "`r`n", "`n"
[System.IO.File]::WriteAllText($ManifestPath, ($jsonOut + "`n"), $Utf8NoBom)

$sb = New-Object System.Text.StringBuilder
[void]$sb.Append("# 更新日志（Changelog）`n`n")
[void]$sb.Append("本文件记录 **White Knuckle 简体中文汉化与控制中心** 的历史版本变更，与 ``manifest.json`` 保持同步。`n`n")
foreach ($h in $allHistory) {
    [void]$sb.Append("## v$($h.version) ($($h.date))`n`n")
    foreach ($n in $h.notes) {
        [void]$sb.Append("- $n`n")
    }
    [void]$sb.Append("`n")
}
[System.IO.File]::WriteAllText($ChangelogPath, $sb.ToString(), $Utf8NoBom)

Write-Host "完成！已保留 $($allHistory.Count) 条历史记录并同步更新 manifest.json 与 CHANGELOG.md。" -ForegroundColor Green
Write-Host "接下来可在仓库目录检查 git diff 后执行 git add / git commit / git push。" -ForegroundColor Green
