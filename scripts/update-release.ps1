#!/usr/bin/env pwsh
<#
.SYNOPSIS
    通用清单自动更新：查询 GitHub Release 最新版本，改写 bucket 里对应 json。
.DESCRIPTION
    和 update-wu.ps1 同一套思路，但把仓库名、清单路径、资产名做成参数，
    这样新加的 app 只要在 workflow 里调一次就行，不用再复制一份脚本。

    只做“最小改动”：仅替换 version、下载 URL 里的版本号、以及 SHA256，
    尽量保持原清单格式（缩进、换行、字段顺序）不变。
.PARAMETER Repo
    GitHub 仓库，格式 owner/name。
.PARAMETER Manifest
    清单文件路径。
.PARAMETER AssetName
    需要计算哈希的 Release 资产文件名。
.EXAMPLE
    ./scripts/update-release.ps1 -Repo chenxiang0010/scoop-fast -Manifest bucket/scoop-fast.json -AssetName scoop-fast.exe
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repo,
    [Parameter(Mandatory = $true)][string]$Manifest,
    [Parameter(Mandatory = $true)][string]$AssetName
)

# 遇到错误立即终止，避免用坏数据写回清单
$ErrorActionPreference = 'Stop'
# 关闭下载进度条，加快大文件下载
$ProgressPreference = 'SilentlyContinue'
# 部分老环境需要显式开 TLS1.2，Linux 上是空操作
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

# 把结果写入 GitHub Actions 的输出文件（本地运行则跳过）
function Set-GithubOutput {
    param([string]$Key, [string]$Value)
    if ($env:GITHUB_OUTPUT) {
        "$Key=$Value" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
    }
}

# 请求 GitHub 接口拿最新 release，有 token 就用 token 提升配额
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

# 1) 读清单取当前版本
$json = [IO.File]::ReadAllText($Manifest)
$current = ($json | ConvertFrom-Json).version
Write-Host "当前版本: $current"

# 2) 查最新 release 并比较
$rel = Get-LatestRelease -RepoName $Repo
$new = $rel.tag_name.TrimStart('v', 'V')
Write-Host "最新版本: $new"
if ($new -eq $current) {
    Write-Host "已是最新，无需更新。"
    Set-GithubOutput -Key 'changed' -Value 'false'
    Set-GithubOutput -Key 'version' -Value $new
    exit 0
}

# 3) 在 release 资产里找目标文件
$asset = $rel.assets | Where-Object { $_.name -eq $AssetName } | Select-Object -First 1
if (-not $asset) {
    throw "在 $Repo 的 release $new 中未找到资产 $AssetName"
}
$url = $asset.browser_download_url
Write-Host "下载地址: $url"

# 4) 优先用 release 资产自带的 digest（GitHub API 直接返回 sha256:xxx），无需下载
$hash = $null
if ($asset.digest -and $asset.digest -match '^sha256:([0-9a-fA-F]{64})$') {
    $hash = $Matches[1].ToLower()
    Write-Host "SHA256(digest): $hash"
}
else {
    Write-Host "资产未提供 sha256 digest，改为下载后计算（较慢）"
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N') + [IO.Path]::GetExtension($AssetName))
    try {
        Invoke-WebRequest -Uri $url -OutFile $tmp
        $hash = (Get-FileHash -Path $tmp -Algorithm SHA256).Hash.ToLower()
    }
    finally {
        Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
    }
    Write-Host "SHA256(file): $hash"
}

# 5) 原地最小改动
$old = [regex]::Escape($current)
$newJson = $json
# 5.1 版本号字段
$newJson = $newJson -replace ('(?m)^(\s*"version"\s*:\s*)"[^"]+"'), ('$1"' + $new + '"')
# 5.2 只替换具体版本的下载地址，避免误伤 autoupdate 里的 v$version 模板
$newJson = $newJson -replace ('releases/download/v' + $old + '/'), ('releases/download/v' + $new + '/')
# 5.3 SHA256
$newJson = $newJson -replace ('"hash"\s*:\s*"[0-9a-fA-F]{64}"'), ('"hash": "' + $hash + '"')

# 6) 校验：必须能解析，且版本已变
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
