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
"" | Set-Content $log -Encoding UTF8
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

while ($true) {
  $job = Get-ChildItem -Path $queue -Filter '*.ps1' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -First 1
  if (-not $job) { Start-Sleep -Milliseconds 400; continue }
  $id = [IO.Path]::GetFileNameWithoutExtension($job.Name)
  $script = Get-Content -Path $job.FullName -Raw -Encoding UTF8
  $result = Join-Path $done ($id + '.out')
  Remove-Item $job.FullName -Force -ErrorAction SilentlyContinue
  if (Test-Path $result) { Remove-Item $result -Force -ErrorAction SilentlyContinue }
  W ("RUN " + $id)
  try {
    $raw = & $ps7 -NoLogo -NoProfile -NonInteractive -Command $script 2>&1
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
  [IO.File]::WriteAllText($result, $payload, [Text.UTF8Encoding]::new($false))
  W ("DONE " + $id)
}
