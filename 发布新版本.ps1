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
$FileList = @('WhiteKnuckleCN.dll', 'zh_ui.json', 'zh_loc.json', 'zh_lore.json', 'zh_regex.json')

if ($SyncFromGameDir) {
    $gamePlug = Join-Path $SyncFromGameDir 'BepInEx\plugins\WhiteKnuckleCN'
    Write-Host "1. 从指定游戏目录同步文件到 payload/WhiteKnuckleCN ..."
    foreach ($f in $FileList) {
        $src = Join-Path $gamePlug $f
        if (-not (Test-Path -LiteralPath $src)) { throw "缺少源文件：$src" }
        Copy-Item -LiteralPath $src -Destination (Join-Path $Payload $f) -Force
    }
} else {
    Write-Host "1. 直接使用仓库 payload/WhiteKnuckleCN 作为发布构建源（不覆盖本地词库）..."
}

Write-Host "2. 校验 JSON 并计算 SHA-256 (v$Version) ..."
$files = @()
foreach ($f in $FileList) {
    $fp = Join-Path $Payload $f
    if (-not (Test-Path -LiteralPath $fp)) { throw "缺少发布文件：$fp" }
    if ($f -like '*.json') {
        $raw = [System.IO.File]::ReadAllText($fp, [System.Text.Encoding]::UTF8)
        if ($raw.Length -gt 0 -and [int]$raw[0] -eq 0xFEFF) { $raw = $raw.Substring(1) }
        $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $ser.MaxJsonLength = 67108864
        if ($f -eq 'zh_ui.json' -or $f -eq 'zh_lore.json') {
            $null = $ser.Deserialize($raw, [System.Collections.Generic.Dictionary[string, string]])
        } elseif ($f -eq 'zh_loc.json') {
            $null = $ser.Deserialize($raw, [System.Collections.Generic.Dictionary[string, System.Collections.Generic.Dictionary[string, string]]])
        } else {
            $null = $ser.DeserializeObject($raw)
        }
    }
    $files += [ordered]@{
        name   = $f
        path   = "payload/WhiteKnuckleCN/$f"
        size   = (Get-Item -LiteralPath $fp).Length
        sha256 = (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash.ToUpper()
    }
}

$today = (Get-Date).ToUniversalTime().AddHours(8).ToString('yyyy-MM-dd')

# Preserve existing release history and prevent accidental overwrite
$history = @()
if (Test-Path -LiteralPath $ManifestPath) {
    $oldRaw = [System.IO.File]::ReadAllText($ManifestPath, [System.Text.Encoding]::UTF8)
    if ($oldRaw.Length -gt 0 -and [int]$oldRaw[0] -eq 0xFEFF) { $oldRaw = $oldRaw.Substring(1) }
    $old = $oldRaw | ConvertFrom-Json
    if ($old -and $old.history) {
        foreach ($h in $old.history) {
            if ($h.version -eq $Version) {
                throw "manifest.json 中已存在版本 v$Version，请更换新版本号以避免重复发版。"
            }
            $history += [ordered]@{
                version = $h.version
                date    = $h.date
                notes   = @($h.notes)
            }
        }
    }
}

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

# Regenerate CHANGELOG.md from the same release history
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
