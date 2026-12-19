#!/usr/bin/env pwsh
<#
.SYNOPSIS
    更新入口：依次调用各清单的更新脚本，单个失败不阻断其它。

.DESCRIPTION
    GitHub Actions 只跑这一个脚本，由它按任务列表去跑真正干活的脚本。
    每个子脚本都是独立的 pwsh 进程，环境变量（如 GITHUB_TOKEN）自动继承。
    子脚本失败只记录并继续，最后汇总；退出码始终为 0，让 workflow 能提交其它已成功的更新。

.PARAMETER Only
    只跑指定名字的任务（本地调试用），如 -Only wu,tailremote。不传则全部跑。
#>
[CmdletBinding()]
param(
    [string[]]$Only
)

# 顶层不设 Stop：外部子脚本的非零退出码走 $LASTEXITCODE 判断，不靠异常
$ErrorActionPreference = 'Stop'

# 任务列表：集中在这里，新增/删除清单只改这一处，workflow 不用动
$tasks = @(
    @{ Name = 'opencode-desktop';     Script = 'update-opencode.ps1';   Args = @('-Manifest','bucket/opencode-desktop.json','-ApiUrl','https://opencode.ai/update/api/latest/desktop') }
    @{ Name = 'opencode-desktop-dev'; Script = 'update-opencode.ps1';   Args = @('-Manifest','bucket/opencode-desktop-dev.json','-ApiUrl','https://opencode.ai/update/api/dev/desktop') }
    @{ Name = 'rscode';               Script = 'update-rscode.ps1';     Args = @() }
    @{ Name = 'tailremote';           Script = 'update-tailremote.ps1'; Args = @() }
    @{ Name = 'wu';                   Script = 'update-release.ps1';    Args = @('-Repo','dstrml/wu','-Manifest','bucket/wu.json','-AssetName','Wu-x86_64.exe') }
    @{ Name = 'scoop-fast';           Script = 'update-release.ps1';    Args = @('-Repo','chenxiang0010/scoop-fast','-Manifest','bucket/scoop-fast.json','-AssetName','scoop-fast.exe') }
    @{ Name = 'doubao-voice-input';   Script = 'update-release.ps1';    Args = @('-Repo','EvanDbg/doubao-ime-win','-Manifest','bucket/doubao-voice-input.json','-AssetName','doubao-voice-input.exe') }
)

if ($Only) {
    $tasks = @($tasks | Where-Object { $Only -contains $_.Name })
}

$failed = @()
foreach ($t in $tasks) {
    Write-Host ('' )
    Write-Host ('=== ' + $t.Name + ' ===')
    $scriptPath = Join-Path $PSScriptRoot $t.Script
    $taskArgs = $t.Args
    & pwsh -NoProfile -File $scriptPath @taskArgs
    if ($LASTEXITCODE -ne 0) {
        $failed += $t.Name
        Write-Warning ('[' + $t.Name + '] 更新失败，退出码 ' + $LASTEXITCODE)
    }
}

# 汇总
$ok = $tasks.Count - $failed.Count
Write-Host ('')
Write-Host ('=== 汇总 ===')
Write-Host ('共 ' + $tasks.Count + ' 项，成功 ' + $ok + ' 项，失败 ' + $failed.Count + ' 项')
if ($failed.Count -gt 0) {
    $msg = '清单更新失败: ' + ($failed -join ', ')
    Write-Warning $msg
    # 在 GitHub Actions 里发一条注解，失败可见但不让 job 变红
    if ($env:GITHUB_ACTIONS) { Write-Host ('::warning::' + $msg) }
}

# 退出码始终 0：单个清单失败不阻断其它更新，也不阻止 workflow 提交已成功的清单
exit 0