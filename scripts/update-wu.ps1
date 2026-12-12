#!/usr/bin/env pwsh
<#
.SYNOPSIS
    自动检查 dstrml/wu 的最新 GitHub Release，并把 bucket/wu.json 的
    version / url / hash 更新到最新版本。

.DESCRIPTION
    只做“最小改动”：仅替换 version、下载 URL 中的版本号、以及 SHA256，
    尽量保持原清单格式（缩进、换行、字段顺序）不变。
    可在本地手动运行，也可由 GitHub Actions 定时运行。

.PARAMETER Repo
    GitHub 仓库，默认 dstrml/wu。

.PARAMETER Manifest
    清单文件路径，默认仓库根目录下的 bucket/wu.json。

.PARAMETER AssetName
    需要计算哈希的 Release 资产文件名，默认 Wu-x86_64.exe。
#>
[CmdletBinding()]
param(
    [string]$Repo = 'dstrml/wu',
    [string]$Manifest = (Join-Path (Split-Path $PSScriptRoot -Parent) 'bucket/wu.json'),
    [string]$AssetName = 'Wu-x86_64.exe'
)

# 遇到错误立即终止，避免用坏数据写回清单
$ErrorActionPreference = 'Stop'
# 关闭下载进度条，加快大文件下载
$ProgressPreference = 'SilentlyContinue'
# 尽量启用 TLS1.2（部分老环境需要；Linux 上是空操作，容错处理）
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

# 把结果写入 GitHub Actions 的输出文件（本地运行则为空，不处理）
function Set-GithubOutput {
    param(
        [string]$Key,
        [string]$Value
    )
    # 只有运行在 CI 里（GITHUB_OUTPUT 存在）才写入
    if ($env:GITHUB_OUTPUT) {
        "$Key=$Value" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
    }
}

# 请求 GitHub 接口拿到最新 release 信息，有 token 就用 token 提升配额
function Get-LatestRelease {
    param([string]$RepoName)
    $headers = @{
        'User-Agent' = 'scoop-bucket-updater'
        'Accept'     = 'application/vnd.github+json'
    }
    # GitHub Actions 默认注入 GITHUB_TOKEN，用它避免匿名限流
    if ($env:GITHUB_TOKEN) {
        $headers['Authorization'] = "Bearer $($env:GITHUB_TOKEN)"
    }
    return Invoke-RestMethod -Uri "https://api.github.com/repos/$RepoName/releases/latest" -Headers $headers
}

# 1) 读取本地清单并取当前版本
$json = [IO.File]::ReadAllText($Manifest)
$current = ($json | ConvertFrom-Json).version
Write-Host "当前版本: $current"

# 2) 查询最新 release，比较版本
$rel = Get-LatestRelease -RepoName $Repo
$new = $rel.tag_name.TrimStart('v', 'V')
Write-Host "最新版本: $new"

if ($new -eq $current) {
    Write-Host "已是最新，无需更新。"
    Set-GithubOutput -Key 'changed' -Value 'false'
    Set-GithubOutput -Key 'version' -Value $new
    exit 0
}

# 3) 在 release 资产里找到目标文件
$asset = $rel.assets | Where-Object { $_.name -eq $AssetName } | Select-Object -First 1
if (-not $asset) {
    throw "在 $Repo 的 release $new 中未找到资产 $AssetName"
}
$url = $asset.browser_download_url
Write-Host "下载地址: $url"

# 4) 优先使用 release 资产自带的 digest（GitHub API 直接返回 sha256:xxx），无需下载
#    只有拿不到 digest 时才回退到“下载文件再算哈希”
$hash = $null
if ($asset.digest -and $asset.digest -match '^sha256:([0-9a-fA-F]{64})$') {
    $hash = $Matches[1].ToLower()
    Write-Host "SHA256(digest): $hash"
}
else {
    Write-Host "资产未提供 sha256 digest，改为下载后计算（较慢）"
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("wu-" + [guid]::NewGuid().ToString('N') + ".exe")
    try {
        Invoke-WebRequest -Uri $url -OutFile $tmp
        $hash = (Get-FileHash -Path $tmp -Algorithm SHA256).Hash.ToLower()
    }
    finally {
        Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
    }
    Write-Host "SHA256(file): $hash"
}

# 5) 原地最小改动：只替换 version、URL 里的旧版本号、以及 hash
$old = [regex]::Escape($current)
$newJson = $json

# 5.1 版本号字段
$newJson = $newJson -replace ('(?m)^(\s*"version"\s*:\s*)"[^"]+"'), ('$1"' + $new + '"')

# 5.2 只替换具体版本的下载地址，避免误伤 autoupdate 里的 v$version 模板
$newJson = $newJson -replace ('releases/download/v' + $old + '/'), ('releases/download/v' + $new + '/')

# 5.3 SHA256（清单里只有一个 hash 字段）
$newJson = $newJson -replace ('"hash"\s*:\s*"[0-9a-fA-F]{64}"'), ('"hash": "' + $hash + '"')

# 6) 校验结果：必须能解析，且版本已变成新版本
$check = $newJson | ConvertFrom-Json
if ($check.version -ne $new) {
    throw "更新失败：写入后的版本为 $($check.version)，期望 $new"
}
if ($newJson -eq $json) {
    throw "更新失败：内容未发生变化，可能清单结构不符合预期"
}

# 7) 以无 BOM 的 UTF-8 写回，保留原有 LF 换行
[IO.File]::WriteAllText($Manifest, $newJson, (New-Object System.Text.UTF8Encoding($false)))

Write-Host "已更新: $current -> $new"
Set-GithubOutput -Key 'changed' -Value 'true'
Set-GithubOutput -Key 'version' -Value $new
