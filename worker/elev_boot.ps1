# 确保提权 worker 存活；跨会话/重启后调用一次即可。
# 环境变量：ELEV_DIR（队列根目录）、ELEV_PWSH（PS7 路径）、ELEV_WORKER（worker 脚本路径）
$ErrorActionPreference = 'Stop'
$dir    = if ($env:ELEV_DIR) { $env:ELEV_DIR } else { Join-Path $PSScriptRoot '.elev' }
$run    = Join-Path $PSScriptRoot 'elev_run.ps1'
$worker = if ($env:ELEV_WORKER) { $env:ELEV_WORKER } else { Join-Path $PSScriptRoot 'elev_worker.ps1' }
$ps7    = if ($env:ELEV_PWSH) { $env:ELEV_PWSH } else { 'C:\Program Files\PowerShell\7\pwsh.exe' }

# 与 worker 相同的 Mutex 名，用于轻量探测（不执行任何脚本）
$mutexName = 'Global\DshElevatedPs_' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($dir)).Replace('/','_').Replace('+','_').Replace('=','')
function Test-WorkerMutex {
  $m = $null
  try {
    $m = New-Object System.Threading.Mutex($false, $mutexName)
    return (-not $m.WaitOne(0))   # 能拿到 => 没有实例持有 => worker 不在
  } catch {
    # 名称退化路径
    try {
      $short = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($dir))[0..7])
      $m = New-Object System.Threading.Mutex($false, ('Global\DshElevatedPs_' + $short))
      return (-not $m.WaitOne(0))
    } catch { return $false }
  } finally { if ($m) { $m.Dispose() } }
}

# 功能探测：写一个临时脚本文件，用 -ScriptFile 投递无害 PING。
# 跨完整性级别时 Mutex 句柄访问不可靠，功能探测才是权威判断。
function Test-Worker {
  try {
    $probeFile = Join-Path $env:TEMP ('dsh_elev_probe_' + [guid]::NewGuid().ToString('N') + '.ps1')
    [IO.File]::WriteAllText($probeFile, '"PING_" + $PID', [Text.UTF8Encoding]::new($false))
    $out = & $run -TimeoutSec 3 -ScriptFile $probeFile 2>&1 | Out-String
    Remove-Item $probeFile -Force -ErrorAction SilentlyContinue
    if ($out -match 'PING_\d+') { return $true }
  } catch {}
  return $false
}

if (Test-Worker) {
    Write-Output 'WORKER_ALREADY_RUNNING'
    exit 0
}

Write-Output 'WORKER_DOWN - starting elevated worker (UAC prompt expected)...'
if (-not (Test-Path $ps7)) { Write-Output "ERROR: PS7 not found at $ps7"; exit 2 }
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
foreach ($p in @((Join-Path $dir 'queue'), (Join-Path $dir 'done'))) {
  if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
}
# 只清理超过 30 分钟的陈旧 .tmp / .out 残留，不再整体删除队列目录（避免与运行中的 worker 竞态）
$cutoff = (Get-Date).AddMinutes(-30)
foreach ($p in @((Join-Path $dir 'queue'), (Join-Path $dir 'done'))) {
  Get-ChildItem -LiteralPath $p -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cutoff } | Remove-Item -Force -ErrorAction SilentlyContinue
}

try {
    # Start-Process -ArgumentList 会拆分含空格路径，先暂存 worker 到无空格路径
    $binDir = Join-Path $dir 'bin'
    New-Item -ItemType Directory -Path $binDir -Force | Out-Null
    $stagedWorker = Join-Path $binDir 'elev_worker.ps1'
    Copy-Item -LiteralPath $worker -Destination $stagedWorker -Force
    # -Verb RunAs 不继承环境变量，显式传参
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
    if (Test-Worker) {   # 功能探测：worker 能处理任务才算就绪
        Write-Output 'WORKER_READY'
        exit 0
    }
}
Write-Output 'ERROR: worker did not become ready in 30s'
exit 4
