# 确保提权 worker 存活；跨会话/重启后调用一次即可。
# 环境变量：ELEV_DIR（队列根目录）、ELEV_PWSH（PS7 路径）、ELEV_WORKER（worker 脚本路径）
$ErrorActionPreference = 'Continue'

$dir    = if ($env:ELEV_DIR) { $env:ELEV_DIR } else { Join-Path $env:LOCALAPPDATA 'dsh-elevated-ps' }
$dir    = [IO.Path]::GetFullPath($dir).TrimEnd('\')
$run    = Join-Path $PSScriptRoot 'elev_run.ps1'
$worker = if ($env:ELEV_WORKER) { $env:ELEV_WORKER } else { Join-Path $PSScriptRoot 'elev_worker.ps1' }
$ps7    = if ($env:ELEV_PWSH) { $env:ELEV_PWSH } else { 'C:\Program Files\PowerShell\7\pwsh.exe' }

# --- 心跳探测：worker 主循环与任务执行期间都会刷新；LEB 内更新即视为存活 ---
# 不使用"投递 PING 任务"的方式探活：worker 忙时 PING 会排在队列里得不到执行，
# 造成"忙 == 死"的误判，进而白弹一次 UAC。
$HEARTBEAT_FRESH_SEC = 12
function Test-Heartbeat {
    $hb = Join-Path $dir 'worker.heartbeat'
    if (-not (Test-Path -LiteralPath $hb)) { return $false }
    try {
        $age = ((Get-Date) - (Get-Item -LiteralPath $hb).LastWriteTime).TotalSeconds
        return ($age -ge 0 -and $age -lt $HEARTBEAT_FRESH_SEC)
    } catch { return $false }
}

if (Test-Heartbeat) {
    Write-Output 'WORKER_ALREADY_RUNNING'
    exit 0
}

Write-Output 'WORKER_DOWN - starting elevated worker (UAC prompt expected)...'
if (-not (Test-Path $ps7)) { Write-Output "ERROR: PS7 not found at $ps7"; exit 2 }
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
foreach ($p in @((Join-Path $dir 'queue'), (Join-Path $dir 'done'))) {
  if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
}

# 只清理超过 30 分钟的陈旧中间产物，不整体删除队列（避免与运行中的 worker 竞态）
$cutoff = (Get-Date).AddMinutes(-30)
foreach ($p in @((Join-Path $dir 'queue'), (Join-Path $dir 'done'))) {
  Get-ChildItem -LiteralPath $p -File -ErrorAction SilentlyContinue |
    Where-Object {
      $_.LastWriteTime -lt $cutoff -and (
        $_.Name -like '*.tmp' -or $_.Name -like '*.out' -or $_.Name -like '*.raw' -or $_.Name -like '*.rawerr'
      )
    } |
    Remove-Item -Force -ErrorAction SilentlyContinue
}

# --- 启动 ---
# 不再把 worker 复制到 ProgramData 暂存：含空格路径用引号包裹已足够（已实测），
# 少一个"暂存目录被低权限进程抢占替换"的攻击面。
# -Verb RunAs 不继承环境变量，故队列根与 PS7 路径通过参数显式传递。
try {
    $p = Start-Process -FilePath $ps7 -ArgumentList @(
        '-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File', ('"'+$worker+'"'),
        '-ElevDir', ('"' + $dir + '"'),
        '-ElevPwsh', ('"' + $ps7 + '"'),
        '-TrustedRoot', ('"' + $dir + '"')
    ) -Verb RunAs -PassThru -WindowStyle Hidden -ErrorAction Stop
} catch {
    Write-Output ('ERROR starting worker: ' + $_.Exception.Message)
    exit 3
}
Write-Output ("SPAWNED PID=" + $p.Id + " - waiting for ready...")

$deadline = (Get-Date).AddSeconds(40)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    if (Test-Heartbeat) {
        Write-Output 'WORKER_READY'
        exit 0
    }
}
Write-Output 'ERROR: worker did not become ready in 40s'
exit 4
