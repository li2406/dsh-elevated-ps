param([string]$ElevDir, [string]$ElevPwsh)
$ErrorActionPreference = 'Continue'
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)

# --- 队列根目录：优先 -ElevDir 参数，其次 ELEV_DIR 环境变量 ---
$dir = if ($ElevDir) { $ElevDir } elseif ($env:ELEV_DIR) { $env:ELEV_DIR } else { Join-Path $PSScriptRoot '.elev' }
$dir = [IO.Path]::GetFullPath($dir).TrimEnd('\')

# 安全校验：只接受可信根目录（%LOCALAPPDATA%\dsh-elevated-ps 或 %TEMP%\dsh-elevated-ps），
# 防止低权限进程通过 ELEV_DIR 指向任意目录，诱导高权限 worker 改写其 ACL。
$trustedRoots = @(
  (Join-Path $env:LOCALAPPDATA 'dsh-elevated-ps'),
  (Join-Path $env:TEMP 'dsh-elevated-ps')
) | Where-Object { $_ } | ForEach-Object { [IO.Path]::GetFullPath($_).TrimEnd('\') }
$trusted = $false
foreach ($root in $trustedRoots) {
  if ($dir -ieq $root) { $trusted = $true; break }
}
if (-not $trusted) {
  # 不在可信位置：拒绝执行 ACL 加固，并且不消费该队列
  $badLog = Join-Path ([IO.Path]::GetTempPath()) 'dsh-elevated-ps-rejected.log'
  try {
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
# 修正：IdentityReference 通常是 NTAccount，必须 Translate 成 SID 再比对白名单；
# 判定掩码用 Modify（含 Delete/WriteDAC/WriteOwner 等），不再用 FileSystemRights.Write。
$aclOk = $true
try {
  $meSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  $allowedSids = @($meSid, 'S-1-5-32-544', 'S-1-5-18')   # 当前用户 / Administrators / SYSTEM
  $permMask = [Security.AccessControl.FileSystemRights]::Modify
  $full = [Security.AccessControl.FileSystemRights]::FullControl
  $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'

  function Get-AceSid($ace) {
    if ($ace.IdentityReference -is [Security.Principal.SecurityIdentifier]) { return $ace.IdentityReference.Value }
    try { return $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { return $null }
  }

  foreach ($p in @($dir,$queue,$done)) {
    $acl = Get-Acl -LiteralPath $p
    $acl.SetAccessRuleProtection($true, $false)
    $bad = @($acl.Access | Where-Object {
      $sid = Get-AceSid $_
      ($sid -eq $null) -or (($allowedSids -notcontains $sid) -and (($_.FileSystemRights -band $permMask) -ne 0))
    })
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
  # 加固失败不再静默继续：队列可能被低权限用户写入，直接退出并留下明确记录
  W 'WORKER EXIT: ACL hardening failed, refusing to serve queue'
  if ($singleton) { $singleton.ReleaseMutex(); $singleton.Dispose() }
  exit 6
}

# --- 心跳：主循环每轮更新，供前端判断存活（不占用任务槽） ---
function Update-Heartbeat {
  try {
    [IO.File]::WriteAllText($heartbeat, ("{0}|{1}" -f $PID, (Get-Date).ToUniversalTime().ToString('o')), [Text.UTF8Encoding]::new($false))
  } catch {}
}
Update-Heartbeat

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

    # --- 任务有效期校验：前端在首行写入 #@deadline=<ticks>，过期任务拒绝执行 ---
    $expired = $false
    try {
      $first = Get-Content -LiteralPath $jobPath -TotalCount 1 -Encoding UTF8 -ErrorAction Stop
      if ($first -match '^#@deadline=(\d+)$') {
        $expired = ([long]$Matches[1] -lt (Get-Date).Ticks)
      }
    } catch { }

    if ($expired) {
      try {
        [IO.File]::WriteAllText($resultTmp, "EXIT=SKIPPED_EXPIRED`n任务已过期（超过投递时指定的超时时间），未执行。", [Text.UTF8Encoding]::new($false))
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
    try {
      # 用 -File 执行（保证 $LASTEXITCODE / 脚本 exit 语义正确）。
      # 子进程在中文 Windows 上以系统代码页（GBK/936）输出字节，
      # 通过重定向到文件拿到原始字节后显式按该代码页解码，再统一存为 UTF-8。
      $rawOut = Join-Path $done ($id + '.raw')
      $rawErr = Join-Path $done ($id + '.rawerr')
      $proc = Start-Process -FilePath $ps7 -ArgumentList @(
        '-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-NonInteractive','-File', ('"'+$jobPath+'"')
      ) -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput $rawOut -RedirectStandardError $rawErr
      $code = $proc.ExitCode

      # 按 OEM 代码页解码（PowerShell 控制台输出编码），失败则回退 UTF-8
      $oem = $null
      try { $oem = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage) } catch {}
      if (-not $oem) { try { $oem = [Text.Encoding]::GetEncoding(936) } catch { $oem = [Text.Encoding]::UTF8 } }
      $decode = {
        param($file)
        if (-not (Test-Path -LiteralPath $file)) { return @() }
        $bytes = [IO.File]::ReadAllBytes($file)
        if ($bytes.Length -eq 0) { return @() }
        $text = $oem.GetString($bytes)
        return ($text -split "`r?`n")
      }
      $lines = @()
      $lines += & $decode $rawOut
      $errLines = @(& $decode $rawErr)
      if ($errLines.Count -gt 0) { $lines += $errLines }
      Remove-Item $rawOut,$rawErr -Force -ErrorAction SilentlyContinue

      # 去掉末尾因换行产生的空项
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
  # 任何未预料的循环异常都记录下来，避免静默退出后每次调用都要重新 UAC
  W ("LOOP_FATAL " + ($_ | Out-String))
} finally {
  if ($singleton) { try { $singleton.ReleaseMutex() } catch {}; $singleton.Dispose() }
}
