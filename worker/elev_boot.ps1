# 一键确保提权 worker 存活；跨会话/重启后调用一次即可。
# 用法: & '<插件目录>\worker\elev_boot.ps1'
# 可选环境变量：ELEV_DIR（队列根目录）、ELEV_PWSH（PS7 路径）、ELEV_WORKER（worker 脚本路径）
$ErrorActionPreference = 'Stop'
$dir    = if ($env:ELEV_DIR) { $env:ELEV_DIR } else { Join-Path $PSScriptRoot '.elev' }
$run    = Join-Path $PSScriptRoot 'elev_run.ps1'
$worker = if ($env:ELEV_WORKER) { $env:ELEV_WORKER } else { Join-Path $PSScriptRoot 'elev_worker.ps1' }
$ps7    = if ($env:ELEV_PWSH) { $env:ELEV_PWSH } else { 'C:\Program Files\PowerShell\7\pwsh.exe' }

function Test-Worker {
    try {
        $out = & $run -Script '"PING_" + $PID' -TimeoutSec 3 2>&1 | Out-String
        if ($out -match 'PING_\d+') { return $true }
    } catch {}
    return $false
}

if (Test-Worker) {
    Write-Output 'WORKER_ALREADY_RUNNING'
    & $run -Script '"PID=" + $PID + " ADMIN=" + ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)'
    exit 0
}

Write-Output 'WORKER_DOWN - starting elevated worker (UAC prompt expected)...'
if (-not (Test-Path $ps7)) { Write-Output "ERROR: PS7 not found at $ps7"; exit 2 }
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
foreach ($p in @((Join-Path $dir 'queue'), (Join-Path $dir 'done'))) {
  if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
}
# 清掉可能残留的陈旧队列/结果
Remove-Item (Join-Path $dir 'queue') -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item (Join-Path $dir 'done') -Recurse -Force -ErrorAction SilentlyContinue

try {
    # Start-Process -ArgumentList splits paths that contain spaces even as a
    # single array element, so stage the worker script into a space-free path
    # under the queue root before launching it.
    $binDir = Join-Path $dir 'bin'
    New-Item -ItemType Directory -Path $binDir -Force | Out-Null
    $stagedWorker = Join-Path $binDir 'elev_worker.ps1'
    Copy-Item -LiteralPath $worker -Destination $stagedWorker -Force
    # Also stage elev_run.ps1 with the same queue-root layout for consistency.
    $stagedRun = Join-Path $binDir 'elev_run.ps1'
    if (Test-Path (Join-Path $PSScriptRoot 'elev_run.ps1')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'elev_run.ps1') -Destination $stagedRun -Force
    }
    # -Verb RunAs does not inherit environment variables, so pass the queue
    # root and PS7 path explicitly. Quote values that may contain spaces.
    $p = Start-Process -FilePath $ps7 -ArgumentList @(
        '-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File', $stagedWorker,
        '-ElevDir', ('"' + $dir + '"'),
        '-ElevPwsh', ('"' + $ps7 + '"')
    ) -Verb RunAs -PassThru -WindowStyle Hidden -ErrorAction Stop
} catch {
    Write-Output ('ERROR starting worker: ' + $_.Exception.Message)
    exit 3
}
Write-Output ("SPAWNED PID=" + $p.Id + " - waiting for ready...")

$deadline = (Get-Date).AddSeconds(30)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    if (Test-Worker) {
        Write-Output 'WORKER_READY'
        & $run -Script '"PID=" + $PID + " ADMIN=" + ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)'
        exit 0
    }
}
Write-Output 'ERROR: worker did not become ready in 30s (UAC可能被拒)'
exit 4
