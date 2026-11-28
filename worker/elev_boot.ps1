# 确保提权 worker 存活；跨会话/重启后调用一次即可。
# 环境变量：ELEV_DIR（队列根目录）、ELEV_PWSH（PS7 路径）、ELEV_WORKER（worker 脚本路径）
$ErrorActionPreference = 'Stop'

$dir    = if ($env:ELEV_DIR) { $env:ELEV_DIR } else { Join-Path $env:LOCALAPPDATA 'dsh-elevated-ps' }
$dir    = [IO.Path]::GetFullPath($dir).TrimEnd('\')
$run    = Join-Path $PSScriptRoot 'elev_run.ps1'
$worker = if ($env:ELEV_WORKER) { $env:ELEV_WORKER } else { Join-Path $PSScriptRoot 'elev_worker.ps1' }
$ps7    = if ($env:ELEV_PWSH) { $env:ELEV_PWSH } else { 'C:\Program Files\PowerShell\7\pwsh.exe' }

# --- 功能探测：写临时脚本文件，用 -ScriptFile 投递无害 PING ---
function Test-Worker {
    $probeFile = Join-Path $env:TEMP ('dsh_elev_probe_' + [guid]::NewGuid().ToString('N') + '.ps1')
    try {
        [IO.File]::WriteAllText($probeFile, '"PING_" + $PID', [Text.UTF8Encoding]::new($false))
        $out = & $run -TimeoutSec 3 -ScriptFile $probeFile 2>&1 | Out-String
        if ($out -match 'PING_\d+') { return $true }
    } catch {
    } finally {
        Remove-Item $probeFile -Force -ErrorAction SilentlyContinue
    }
    return $false
}

# --- 心跳探测：worker 主循环每轮写时间戳；10 秒内更新即视为存活（不占任务槽） ---
function Test-Heartbeat {
    $hb = Join-Path $dir 'worker.heartbeat'
    if (-not (Test-Path -LiteralPath $hb)) { return $false }
    try {
        $age = ((Get-Date) - (Get-Item -LiteralPath $hb).LastWriteTime).TotalSeconds
        return ($age -ge 0 -and $age -lt 10)
    } catch { return $false }
}

# 心跳新鲜 或 功能探测通过 => 已就绪
if ((Test-Heartbeat) -or (Test-Worker)) {
    Write-Output 'WORKER_ALREADY_RUNNING'
    exit 0
}

Write-Output 'WORKER_DOWN - starting elevated worker (UAC prompt expected)...'
if (-not (Test-Path $ps7)) { Write-Output "ERROR: PS7 not found at $ps7"; exit 2 }
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
foreach ($p in @((Join-Path $dir 'queue'), (Join-Path $dir 'done'))) {
  if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
}
# 只清理超过 30 分钟的陈旧 .tmp 残留，不整体删除队列（避免与运行中的 worker 竞态）
$cutoff = (Get-Date).AddMinutes(-30)
foreach ($p in @((Join-Path $dir 'queue'), (Join-Path $dir 'done'))) {
  Get-ChildItem -LiteralPath $p -File -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt $cutoff -and ($_.Name -like '*.tmp' -or $_.Name -like '*.out') } |
    Remove-Item -Force -ErrorAction SilentlyContinue
}

# --- 暂存 worker 到无空格的固定路径 ---
# 用户目录可能含空格（C:\Users\John Smith\...），必须换到无空格位置；
# 同时复制后校验 SHA256，防止 Copy 与 Start-Process 之间被同用户进程替换（TOCTOU）。
$stageDir = 'C:\ProgramData\dsh-elevated-ps\bin'
try {
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
} catch {
    Write-Output "ERROR: cannot create staging dir $stageDir"
    exit 3
}
$stagedWorker = Join-Path $stageDir 'elev_worker.ps1'
try {
    Copy-Item -LiteralPath $worker -Destination $stagedWorker -Force
    $srcHash = (Get-FileHash -LiteralPath $worker -Algorithm SHA256).Hash
    $dstHash = (Get-FileHash -LiteralPath $stagedWorker -Algorithm SHA256).Hash
    if ($srcHash -ne $dstHash) {
        Write-Output 'ERROR: staged worker hash mismatch (possible tampering)'
        exit 3
    }
} catch {
    Write-Output ('ERROR staging worker: ' + $_.Exception.Message)
    exit 3
}

# --- 启动（-Verb RunAs 不继承环境变量，参数显式传递；含空格值必须加引号） ---
try {
    $p = Start-Process -FilePath $ps7 -ArgumentList @(
        '-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File', ('"'+$stagedWorker+'"'),
        '-ElevDir', ('"' + $dir + '"'),
        '-ElevPwsh', ('"' + $ps7 + '"')
    ) -Verb RunAs -PassThru -WindowStyle Hidden -ErrorAction Stop
} catch {
    Write-Output ('ERROR starting worker: ' + $_.Exception.Message)
    exit 3
}
Write-Output ("SPAWNED PID=" + $p.Id + " - waiting for ready...")

$deadline = (Get-Date).AddSeconds(40)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    if ((Test-Heartbeat) -or (Test-Worker)) {
        Write-Output 'WORKER_READY'
        exit 0
    }
}
Write-Output 'ERROR: worker did not become ready in 40s'
exit 4
