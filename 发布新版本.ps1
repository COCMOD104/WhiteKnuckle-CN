param(
    [Parameter(Mandatory=$true)][string]$Version,
    [Parameter(Mandatory=$true)][string]$Note
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$GamePlug = 'D:\SteamLibrary\steamapps\common\White Knuckle\BepInEx\plugins\WhiteKnuckleCN'
$Payload  = Join-Path $Root 'payload\WhiteKnuckleCN'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

Write-Host "1. 同步最新插件与词库到 payload/WhiteKnuckleCN ..."
foreach ($f in @('WhiteKnuckleCN.dll', 'zh_ui.json', 'zh_loc.json', 'zh_lore.json', 'zh_regex.json')) {
    Copy-Item (Join-Path $GamePlug $f) (Join-Path $Payload $f) -Force
}

Write-Host "2. 重新计算 SHA-256 并更新 manifest.json (v$Version) ..."
$files = @()
foreach ($f in @('WhiteKnuckleCN.dll', 'zh_ui.json', 'zh_loc.json', 'zh_lore.json', 'zh_regex.json')) {
    $fp = Join-Path $Payload $f
    $files += @{
        name   = $f
        path   = "payload/WhiteKnuckleCN/$f"
        size   = (Get-Item $fp).Length
        sha256 = (Get-FileHash -Path $fp -Algorithm SHA256).Hash.ToUpper()
    }
}

$today = (Get-Date).ToUniversalTime().AddHours(8).ToString('yyyy-MM-dd')
$manifest = @{
    version     = $Version
    gameVersion = "0.70k"
    updatedAt   = $today
    changelog   = @($Note)
    files       = $files
}
[System.IO.File]::WriteAllText((Join-Path $Root 'manifest.json'), ($manifest | ConvertTo-Json -Depth 8), $Utf8NoBom)
[System.IO.File]::WriteAllText((Join-Path $GamePlug 'version.json'), (@{ version = $Version; updatedAt = $today } | ConvertTo-Json), $Utf8NoBom)

Write-Host "完成！现在在仓库目录执行 git add . ; git commit -m 'v$Version' ; git push 即可让朋友一键拉取更新。" -ForegroundColor Green
