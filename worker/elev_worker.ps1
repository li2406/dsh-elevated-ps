param([string]$ElevDir, [string]$ElevPwsh, [string]$TrustedRoot)
$ErrorActionPreference = 'Continue'

# --- 队列根目录：优先 -ElevDir 参数，其次 ELEV_DIR 环境变量 ---
$dir = if ($ElevDir) { $ElevDir } elseif ($env:ELEV_DIR) { $env:ELEV_DIR } else { Join-Path $env:LOCALAPPDATA 'dsh-elevated-ps' }
$dir = [IO.Path]::GetFullPath($dir).TrimEnd('\')

# 可信根：-TrustedRoot 参数 > ELEV_TRUSTED_ROOT 环境变量（由 index.js 传入的配置值）
if (-not $TrustedRoot) { $TrustedRoot = $env:ELEV_TRUSTED_ROOT }
$trustedRoots = @(
  (Join-Path $env:LOCALAPPDATA 'dsh-elevated-ps'),
  (Join-Path $env:TEMP 'dsh-elevated-ps')
)
if ($TrustedRoot) { $trustedRoots += $TrustedRoot }
$trustedRoots = $trustedRoots | Where-Object { $_ } | ForEach-Object { [IO.Path]::GetFullPath($_).TrimEnd('\') }
$trusted = $false
foreach ($root in $trustedRoots) {
  if ($dir -ieq $root) { $trusted = $true; break }
}
if (-not $trusted) {
  try {
    $badLog = Join-Path ([IO.Path]::GetTempPath()) 'dsh-elevated-ps-rejected.log'
    Add-Content -Path $badLog -Value ("[{0}] REJECT untrusted ElevDir={1}" -f (Get-Date -Format 'HH:mm:ss'), $dir) -Encoding UTF8
  } catch {}
  exit 5
}

$queue = Join-Path $dir 'queue'
$done = Join-Path $dir 'done'
$log = Join-Path $dir 'worker.log'
$heartbeat = Join-Path $dir 'worker.heartbeat'
$ps7 = if ($ElevPwsh) { $ElevPwsh } elseif ($env:ELEV_PWSH) { $env:ELEV_PWSH } else { 'C:\Program Files\PowerShell\7\pwsh.exe' }

function W([string]$m){ try { Add-Content -Path $log -Value ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) -Encoding UTF8 } catch {} }

New-Item -ItemType Directory -Path $queue,$done -Force | Out-Null

# --- 单例锁 ---
$mutexName = 'Global\DshElevatedPs_' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($dir)).Replace('/','_').Replace('+','_').Replace('=','')
$singleton = $null
try {
  $singleton = New-Object System.Threading.Mutex($true, $mutexName, [ref]$null)
} catch {
  try {
    $short = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($dir))[0..7])
    $singleton = New-Object System.Threading.Mutex($true, ('Global\DshElevatedPs_' + $short), [ref]$null)
  } catch {}
}
if ($singleton -eq $null -or -not $singleton.WaitOne(0)) {
  if ($singleton) { $singleton.Dispose() }
  exit 0
}

# --- 日志轮转 ---
try {
  if ((Test-Path $log) -and ((Get-Item $log).Length -gt 1MB)) {
    Move-Item -LiteralPath $log -Destination ($log + '.old') -Force
  }
} catch {}
W ("WORKER START PID=" + $PID + " ADMIN=" + ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))

# --- ACL 加固 ---
# IdentityReference 通常是 NTAccount，必须 Translate 成 SID 后与白名单比对。
# 已主动断开继承并重建，因此非白名单 ACE 一律删除（不按权限掩码筛选）：
# 这样 Delete / WriteDAC / WriteOwner 等 Modify 掩码之外的残留也会一并清除，
# 同时收紧 Read —— 队列脚本与 .out 里可能含凭据。
$aclOk = $true
try {
  $meSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  $allowedSids = @($meSid, 'S-1-5-32-544', 'S-1-5-18')   # 当前用户 / Administrators / SYSTEM
  $full = [Security.AccessControl.FileSystemRights]::FullControl
  $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'

  function Get-AceSid($ace) {
    if ($ace.IdentityReference -is [Security.Principal.SecurityIdentifier]) { return $ace.IdentityReference.Value }
    try { return $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { return $null }
  }

  foreach ($p in @($dir,$queue,$done)) {
    $acl = Get-Acl -LiteralPath $p
    $acl.SetAccessRuleProtection($true, $false)
    # 白名单之外一律移除（含无法解析 SID 的 ACE）
    $bad = @($acl.Access | Where-Object { $allowedSids -notcontains (Get-AceSid $_) })
    foreach ($rule in $bad) { $acl.RemoveAccessRule($rule) | Out-Null }
    foreach ($sidStr in $allowedSids) {
      $sid = New-Object System.Security.Principal.SecurityIdentifier($sidStr)
      $hasFull = @($acl.Access | Where-Object { (Get-AceSid $_) -eq $sidStr -and (($_.FileSystemRights -band $full) -eq $full) }).Count -gt 0
      if (-not $hasFull) {
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid,$full,$inherit,'None','Allow')))
      }
    }
    Set-Acl -LiteralPath $p -AclObject $acl
  }
  W 'ACL_HARDENED'
} catch {
  $aclOk = $false
  W ("ACL_HARDEN_FAILED " + $_.Exception.Message)
}
if (-not $aclOk) {
  W 'WORKER EXIT: ACL hardening failed, refusing to serve queue'
  if ($singleton) { $singleton.ReleaseMutex(); $singleton.Dispose() }
  exit 6
}

# --- 心跳：主循环与任务执行期间都刷新，供前端判断存活（不占用任务槽） ---
$script:lastBeat = [datetime]::MinValue
function Update-Heartbeat {
  try {
    [IO.File]::WriteAllText($heartbeat, ("{0}|{1}" -f $PID, [DateTime]::UtcNow.ToString('o')), [Text.UTF8Encoding]::new($false))
    $script:lastBeat = Get-Date
  } catch {}
}
function Update-HeartbeatIfStale([int]$minMs = 1500) {
  if (((Get-Date) - $script:lastBeat).TotalMilliseconds -ge $minMs) { Update-Heartbeat }
}
Update-Heartbeat

# --- 输出解码：严格 UTF-8 优先，非法序列回退 GBK(936) ---
# Start-Process 重定向到文件时，子进程按系统代码页(GBK)输出；`-Command` 包装或
# 管道则会输出 UTF-8。两种都可能出现，因此不假设编码，用严格解码判定。
function Read-DecodedLines([string]$file) {
  if (-not (Test-Path -LiteralPath $file)) { return @() }
  try { $bytes = [IO.File]::ReadAllBytes($file) } catch { return @() }
  if ($bytes.Length -eq 0) { return @() }
  $text = $null
  try {
    $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)   # 非法序列即抛
  } catch {
    try { $text = [Text.Encoding]::GetEncoding(936).GetString($bytes) }
    catch { $text = [Text.Encoding]::UTF8.GetString($bytes) }
  }
  return ($text -split "`r?`n")
}

try {
  while ($true) {
    Update-Heartbeat
    $job = $null
    try {
      $job = Get-ChildItem -Path $queue -Filter '*.ps1' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -First 1
    } catch { }
    if (-not $job) { Start-Sleep -Milliseconds 400; continue }

    $id = [IO.Path]::GetFileNameWithoutExtension($job.Name)
    $jobPath = $job.FullName
    $result = Join-Path $done ($id + '.out')
    $resultTmp = Join-Path $done ($id + '.tmp')

    # --- 任务有效期：首行必须是 #@deadline=<utcTicks>；缺失视为遗留任务，按过期处理 ---
    $expired = $true
    try {
      $first = Get-Content -LiteralPath $jobPath -TotalCount 1 -Encoding UTF8 -ErrorAction Stop
      if ($first -match '^#@deadline=(\d+)$') {
        $expired = ([long]$Matches[1] -lt [DateTime]::UtcNow.Ticks)
      }
    } catch { }

    if ($expired) {
      try {
        [IO.File]::WriteAllText($resultTmp, "EXIT=SKIPPED_EXPIRED`n任务已过期或缺少有效期头（可能是残留任务），未执行。", [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($resultTmp, $result)
      } catch {}
      Remove-Item $jobPath -Force -ErrorAction SilentlyContinue
      W ("SKIP_EXPIRED " + $id)
      continue
    }

    if (Test-Path $result) { Remove-Item $result -Force -ErrorAction SilentlyContinue }
    if (Test-Path $resultTmp) { Remove-Item $resultTmp -Force -ErrorAction SilentlyContinue }
    W ("RUN " + $id)

    $payload = $null
    $rawOut = Join-Path $done ($id + '.raw')
    $rawErr = Join-Path $done ($id + '.rawerr')
    try {
      # 用 -File 执行（保证脚本 exit 语义）。不带 -Wait：执行期间持续刷新心跳，
      # 否则长任务会让 worker 看起来"死了"，触发前端误判与多余的 UAC。
      $proc = Start-Process -FilePath $ps7 -ArgumentList @(
        '-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-NonInteractive',
        '-WorkingDirectory','C:\Windows\System32',
        '-File', ('"'+$jobPath+'"')
      ) -WindowStyle Hidden -PassThru -RedirectStandardOutput $rawOut -RedirectStandardError $rawErr
      while (-not $proc.HasExited) {
        Update-HeartbeatIfStale 1500
        Start-Sleep -Milliseconds 400
      }
      $code = $proc.ExitCode

      $lines = @()
      $lines += Read-DecodedLines $rawOut
      $errLines = @(Read-DecodedLines $rawErr)
      if ($errLines.Count -gt 0) {
        # 独立重定向会丢失 stdout/stderr 交错顺序，用标记区分而不是静默拼接
        $lines += '[stderr]'
        $lines += $errLines
      }
      Remove-Item $rawOut,$rawErr -Force -ErrorAction SilentlyContinue

      while ($lines.Count -gt 0 -and [string]::IsNullOrEmpty($lines[$lines.Count-1])) {
        if ($lines.Count -eq 1) { $lines = @(); break }
        $lines = $lines[0..($lines.Count-2)]
      }
      $lineCount = $lines.Count
      if ($lineCount -gt 1200) {
        $head = $lines[0..999]
        $tail = $lines[($lineCount-200)..($lineCount-1)]
        $out = ($head -join "`n") + "`n<<<TRUNCATED " + ($lineCount - 1200) + " lines>>>`n" + ($tail -join "`n")
      } else {
        $out = $lines -join "`n"
      }
      $payload = "EXIT=$code`n" + $out
    } catch {
      $payload = "EXCEPTION=`n" + ($_ | Out-String)
      Remove-Item $rawOut,$rawErr -Force -ErrorAction SilentlyContinue
    }

    # 结果写盘失败也不能让 worker 退出（磁盘满 / ACL 拒绝）
    try {
      [IO.File]::WriteAllText($resultTmp, $payload, [Text.UTF8Encoding]::new($false))
      [IO.File]::Move($resultTmp, $result)
    } catch {
      W ("RESULT_WRITE_FAILED " + $id + " " + $_.Exception.Message)
    }
    Remove-Item $jobPath -Force -ErrorAction SilentlyContinue
    W ("DONE " + $id)
  }
} catch {
  W ("LOOP_FATAL " + ($_ | Out-String))
} finally {
  if ($singleton) { try { $singleton.ReleaseMutex() } catch {}; $singleton.Dispose() }
}
