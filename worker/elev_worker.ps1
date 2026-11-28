param([string]$ElevDir, [string]$ElevPwsh)
$ErrorActionPreference = 'Continue'
# 队列根目录：优先 -ElevDir 参数，其次 ELEV_DIR 环境变量，否则脚本所在目录的 .elev 子目录
$dir = if ($ElevDir) { $ElevDir } elseif ($env:ELEV_DIR) { $env:ELEV_DIR } else { Join-Path $PSScriptRoot '.elev' }
$queue = Join-Path $dir 'queue'
$done = Join-Path $dir 'done'
$log = Join-Path $dir 'worker.log'
# PS7 可执行文件：优先 -ElevPwsh 参数，其次 ELEV_PWSH 环境变量，否则常见安装路径
$ps7 = if ($ElevPwsh) { $ElevPwsh } elseif ($env:ELEV_PWSH) { $env:ELEV_PWSH } else { 'C:\Program Files\PowerShell\7\pwsh.exe' }

function W([string]$m){ Add-Content -Path $log -Value ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) -Encoding UTF8 }

New-Item -ItemType Directory -Path $queue,$done -Force | Out-Null

# 单例锁：基于绝对路径派生的命名 Mutex，防止多个 worker 同时消费队列
$mutexName = 'Global\DshElevatedPs_' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($dir)).Replace('/','_').Replace('+','_').Replace('=','')
$singleton = $null
try {
  $singleton = New-Object System.Threading.Mutex($true, $mutexName, [ref]$null)
} catch {
  # Mutex 名可能超长或含非法字符，退化为用户目录短哈希
  try {
    $short = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($dir))[0..7])
    $singleton = New-Object System.Threading.Mutex($true, ('Global\DshElevatedPs_' + $short), [ref]$null)
  } catch {}
}
if ($singleton -eq $null -or -not $singleton.WaitOne(0)) {
  # 已有实例在运行，安静退出
  if ($singleton) { $singleton.Dispose() }
  exit 0
}

# 日志轮转：超过 1MB 时归档，不再每次启动清空历史
try {
  if ((Test-Path $log) -and ((Get-Item $log).Length -gt 1MB)) {
    Move-Item -LiteralPath $log -Destination ($log + '.old') -Force
  }
} catch {}
W ("WORKER START PID=" + $PID + " ADMIN=" + ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))

# ACL 加固：断开继承，白名单之外任何带写权限的 ACE 全部剥离（含无法解析的动态 SID）
try {
  $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
  $admins = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
  $system = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
  $writeBits = [Security.AccessControl.FileSystemRights]::Write
  $full = [Security.AccessControl.FileSystemRights]::FullControl
  $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
  $allowed = @($me.Value, $admins.Value, $system.Value)
  foreach ($p in @($dir,$queue,$done)) {
    $acl = Get-Acl -LiteralPath $p
    $acl.SetAccessRuleProtection($true, $false)
    $bad = @($acl.Access | Where-Object {
      ($allowed -notcontains $_.IdentityReference.Value) -and
      (($_.FileSystemRights -band $writeBits) -ne 0)
    })
    foreach ($rule in $bad) { $acl.RemoveAccessRule($rule) | Out-Null }
    foreach ($sid in @($me,$admins,$system)) {
      $hasFull = @($acl.Access | Where-Object { $_.IdentityReference.Value -eq $sid.Value -and (($_.FileSystemRights -band $full) -eq $full) }).Count -gt 0
      if (-not $hasFull) {
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid,$full,$inherit,'None','Allow')))
      }
    }
    Set-Acl -LiteralPath $p -AclObject $acl
  }
  W 'ACL_HARDENED'
} catch { W ("ACL_HARDEN_FAILED " + $_.Exception.Message) }

try {
  while ($true) {
    $job = Get-ChildItem -Path $queue -Filter '*.ps1' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -First 1
    if (-not $job) { Start-Sleep -Milliseconds 400; continue }
    $id = [IO.Path]::GetFileNameWithoutExtension($job.Name)
    $jobPath = $job.FullName
    $result = Join-Path $done ($id + '.out')
    $resultTmp = Join-Path $done ($id + '.tmp')
    if (Test-Path $result) { Remove-Item $result -Force -ErrorAction SilentlyContinue }
    if (Test-Path $resultTmp) { Remove-Item $resultTmp -Force -ErrorAction SilentlyContinue }
    W ("RUN " + $id)
    try {
      # 用 -File 执行队列脚本文件（短路径参数）：脚本内容不进命令行，
      # 规避命令行长度限制，也避免 -Command 传超长脚本时的编码/句柄问题。
      $raw = & $ps7 -NoLogo -NoProfile -ExecutionPolicy Bypass -NonInteractive -File $jobPath 2>&1
      $code = $LASTEXITCODE
      $lineCount = @($raw).Count
      if ($lineCount -gt 1200) {
        $head = @($raw | Select-Object -First 1000)
        $tail = @($raw | Select-Object -Last 200)
        $out = ($head -join "`n") + "`n... [TRUNCATED $($lineCount - 1200) lines] ...`n" + ($tail -join "`n")
      } else {
        $out = $raw | Out-String
      }
      $payload = "EXIT=$code`n" + $out
    } catch {
      $payload = "EXCEPTION=`n" + ($_ | Out-String)
    }
    # 原子写结果：先写 .tmp 再重命名，前端只认 .out
    [IO.File]::WriteAllText($resultTmp, $payload, [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($resultTmp, $result)
    # 执行完成后再删除队列脚本（-File 执行期间文件必须存在）
    Remove-Item $jobPath -Force -ErrorAction SilentlyContinue
    W ("DONE " + $id)
  }
} finally {
  if ($singleton) { $singleton.ReleaseMutex(); $singleton.Dispose() }
}
