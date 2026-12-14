#!/usr/bin/env pwsh
<#
.SYNOPSIS
    自动检查 rokartur/rscode 的最新 GitHub Release，并把 bucket/rscode.json 的
    version / url / hash 更新到最新版本。

.DESCRIPTION
    只做“最小改动”：仅替换 version、下载地址里的版本号、以及两个架构的 SHA256，
    其余格式（缩进、换行、字段顺序）保持不动。SHA256 从 Release 自带的
    win32-x64.json / win32-arm64.json 里读，不用下载整个 zip。
    可在本地手动运行，也可由 GitHub Actions 定时运行。

.PARAMETER Repo
    GitHub 仓库，默认 rokartur/rscode。

.PARAMETER Manifest
    清单文件路径，默认仓库根目录下的 bucket/rscode.json。
#>
[CmdletBinding()]
param(
    [string]$Repo = 'rokartur/rscode',
    [string]$Manifest = (Join-Path (Split-Path $PSScriptRoot -Parent) 'bucket/rscode.json')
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

# 请求 GitHub 接口拿到最新 release，有 token 就用 token 提升配额
function Get-LatestRelease {
    param([string]$RepoName)
    $headers = @{
        'User-Agent' = 'scoop-bucket-updater'
        'Accept'     = 'application/vnd.github+json'
    }
    if ($env:GITHUB_TOKEN) {
        $headers['Authorization'] = "Bearer $($env:GITHUB_TOKEN)"
    }
    return Invoke-RestMethod -Uri "https://api.github.com/repos/$RepoName/releases/latest" -Headers $headers
}

# 从 release 资产里拉一个 JSON 文件并解析，返回对象；找不到资产直接抛异常
function Get-ReleaseJsonAsset {
    param($Release, [string]$AssetName)
    $asset = $Release.assets | Where-Object { $_.name -eq $AssetName } | Select-Object -First 1
    if (-not $asset) { throw "在 release $($Release.tag_name) 中未找到资产 $AssetName" }
    $headers = @{ 'User-Agent' = 'scoop-bucket-updater' }
    if ($env:GITHUB_TOKEN) { $headers['Authorization'] = "Bearer $($env:GITHUB_TOKEN)" }
    return Invoke-RestMethod -Uri $asset.browser_download_url -Headers $headers
}

# 1) 读取清单，拿到当前版本和两个架构的旧 hash
$text = [IO.File]::ReadAllText($Manifest)
$json = $text | ConvertFrom-Json
$current = $json.version
$oldHash64 = $json.architecture.'64bit'.hash
$oldHashArm = $json.architecture.arm64.hash
Write-Host "当前版本: $current"

# 2) 查最新 release，比较版本（tag 去掉前缀 v）
$rel = Get-LatestRelease -RepoName $Repo
$new = $rel.tag_name.TrimStart('v', 'V')
Write-Host "最新版本: $new"

if ($new -eq $current) {
    Write-Host "已是最新，无需更新。"
    Set-GithubOutput -Key 'changed' -Value 'false'
    Set-GithubOutput -Key 'version' -Value $new
    exit 0
}

# 3) 从 release 自带的 json 资产里取两个架构的新 SHA256
$meta64 = Get-ReleaseJsonAsset -Release $rel -AssetName 'win32-x64.json'
$metaArm = Get-ReleaseJsonAsset -Release $rel -AssetName 'win32-arm64.json'
$newHash64 = $meta64.sha256hash
$newHashArm = $metaArm.sha256hash
if (-not $newHash64 -or -not $newHashArm) { throw "release $new 的 json 资产里缺少 sha256hash" }
Write-Host "64bit hash: $newHash64"
Write-Host "arm64 hash: $newHashArm"

# 4) 逐项替换：version、URL 里的版本段、两个 hash
# 用普通字符串替换而不是正则，避免 hash 以数字开头被当成 $1 组号
$text = $text.Replace('"version": "' + $current + '"', '"version": "' + $new + '"')
$text = $text.Replace("/v$current/RSCode-$current-", "/v$new/RSCode-$new-")
$text = $text.Replace($oldHash64, $newHash64)
$text = $text.Replace($oldHashArm, $newHashArm)

# 5) 写回前先校验，坏 JSON 不落盘
$null = $text | ConvertFrom-Json
[IO.File]::WriteAllText($Manifest, $text, (New-Object System.Text.UTF8Encoding($false)))

Write-Host "已更新到 $new"
Set-GithubOutput -Key 'changed' -Value 'true'
Set-GithubOutput -Key 'version' -Value $new
