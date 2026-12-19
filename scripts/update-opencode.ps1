#!/usr/bin/env pwsh
<#
.SYNOPSIS
    从 opencode.ai 的更新接口抓最新桌面版，回写指定的 bucket 清单。

.DESCRIPTION
    Rune 桌面版以 opencode.ai 的更新接口为准（GitHub Release
    里只有安装器 exe 没有 Scoop 用的 zip），scoop 自带的 checkver 抓不到。
    本脚本直接请求指定的更新接口（latest 稳定 / dev 开发），只替换清单里的版本号、
    下载地址里的版本号、以及两个架构的 SHA256，其余格式保持不动。
    稳定版与 dev 版共用本脚本，由 -Manifest 与 -ApiUrl 区分。
    可在本地手动运行，也可由 GitHub Actions 定时运行。

.PARAMETER Manifest
    清单文件路径，默认仓库根目录下的 bucket/opencode-desktop.json；
    dev 版传 bucket/opencode-desktop-dev.json。

.PARAMETER ApiUrl
    更新接口地址，默认 latest（稳定）渠道的 desktop 接口；
    dev 版传 https://opencode.ai/update/api/dev/desktop。
#>
[CmdletBinding()]
param(
    [string]$Manifest = (Join-Path (Split-Path $PSScriptRoot -Parent) 'bucket/opencode-desktop.json'),
    [string]$ApiUrl = 'https://opencode.ai/update/api/latest/desktop'
)

# 出错就停，避免用坏数据写回清单
$ErrorActionPreference = 'Stop'
# 关掉进度条，CI 日志干净点
$ProgressPreference = 'SilentlyContinue'

# 往 GitHub Actions 的 $GITHUB_OUTPUT 追加一行输出；本地运行没有这个变量，直接忽略
function Set-GithubOutput {
    param([string]$Key, [string]$Value)
    if ($env:GITHUB_OUTPUT) {
        "$Key=$Value" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
    }
}

# 请求更新接口，取 desktop/opencode 那个产物；找不到直接抛异常
function Get-DesktopArtifact {
    param([string]$Url)
    $resp = Invoke-RestMethod -Uri $Url -Headers @{
        'User-Agent' = 'scoop-bucket-updater'
        'Accept'     = 'application/json'
    }
    $item = $resp.artifacts | Where-Object { $_.distribution -eq 'opencode' -and $_.name -eq 'desktop' } | Select-Object -First 1
    if (-not $item) { throw "接口里没有 desktop/opencode 产物: $Url" }
    return $item
}

# 从 metadata.files 里取某个文件的信息；键名带点，得走 PSObject.Properties
function Get-FileInfo {
    param($Files, [string]$Name)
    $prop = $Files.PSObject.Properties[$Name]
    if (-not $prop) { throw "接口里没有文件 $Name" }
    return $prop.Value
}

# 只替换某个架构的 hash：匹配 "url": "...<文件名>" 后面那个 "hash": "<64位>"
function Update-Hash {
    param([string]$Text, [string]$FileName, [string]$Hash)
    # 中间允许跨行（[^}] 能匹配换行），这样能跨过 url 与 hash 之间的换行和缩进
    $pattern = '("url"\s*:\s*"[^"]*' + [regex]::Escape($FileName) + '"[^}]*?"hash"\s*:\s*")([0-9a-fA-F]{64})(")'
    # 用 ${1}/${3} 花括号形式：hash 以数字开头时 $1 会被当成 $1x 的组号（实测 $11 会原样留下）
    return [regex]::Replace($Text, $pattern, ('${1}' + $Hash + '${3}'))
}

# 1) 读清单，拿当前版本
$json = [IO.File]::ReadAllText($Manifest)
$current = ($json | ConvertFrom-Json).version
Write-Host "当前版本: $current"

# 2) 拉接口，比版本
$artifact = Get-DesktopArtifact -Url $ApiUrl
$new = $artifact.version
Write-Host "最新版本: $new"

if ($new -eq $current) {
    Write-Host '已是最新，无需更新。'
    Set-GithubOutput -Key 'changed' -Value 'false'
    Set-GithubOutput -Key 'version' -Value $new
    exit 0
}

# 3) 取两个架构的 zip 信息（接口自带 sha256，不用下载）
$files = $artifact.metadata.files
$x64 = Get-FileInfo -Files $files -Name 'opencode-desktop-win-x64.zip'
$arm = Get-FileInfo -Files $files -Name 'opencode-desktop-win-arm64.zip'
Write-Host "x64 sha256: $($x64.sha256)"
Write-Host "arm64 sha256: $($arm.sha256)"

# 4) 原地最小改动
$newJson = $json
# 4.1 顶层 version 字段
$newJson = $newJson -replace '(?m)^(\s*"version"\s*:\s*)"[^"]+"', ('$1"' + $new + '"')
# 4.2 下载地址里的版本号（只动 /files/bin/<旧版本>/，不碰 autoupdate 里的 $version 模板）
$newJson = $newJson -replace ('/files/bin/' + [regex]::Escape($current) + '/'), ('/files/bin/' + $new + '/')
# 4.3 两个架构的 hash
$newJson = Update-Hash -Text $newJson -FileName 'opencode-desktop-win-x64.zip' -Hash $x64.sha256
$newJson = Update-Hash -Text $newJson -FileName 'opencode-desktop-win-arm64.zip' -Hash $arm.sha256

# 5) 校验：能解析、版本对、两个 hash 对
$check = $newJson | ConvertFrom-Json
if ($check.version -ne $new) { throw "更新失败：写入后版本为 $($check.version)，期望 $new" }
if ($check.architecture.'64bit'.hash -ne $x64.sha256) { throw '更新失败：64bit hash 没换对' }
if ($check.architecture.arm64.hash -ne $arm.sha256) { throw '更新失败：arm64 hash 没换对' }
if ($newJson -eq $json) { throw '更新失败：内容没有变化，清单结构可能不符合预期' }

# 6) 无 BOM 写回，保留原有换行
[IO.File]::WriteAllText($Manifest, $newJson, (New-Object System.Text.UTF8Encoding($false)))

Write-Host "已更新: $current -> $new"
Set-GithubOutput -Key 'changed' -Value 'true'
Set-GithubOutput -Key 'version' -Value $new
