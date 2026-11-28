param([Parameter(Mandatory=$true)][string]$Script, [int]$TimeoutSec = 120)

# 队列根目录：优先 ELEV_DIR 环境变量，否则脚本所在目录的 .elev 子目录
$dir = if ($env:ELEV_DIR) { $env:ELEV_DIR } else { Join-Path $PSScriptRoot '.elev' }
$queue = Join-Path $dir 'queue'
$done = Join-Path $dir 'done'
New-Item -ItemType Directory -Path $queue,$done -Force | Out-Null
$id = [guid]::NewGuid().ToString('N')
$tmp = Join-Path $queue ($id + '.tmp')
$job = Join-Path $queue ($id + '.ps1')
$result = Join-Path $done ($id + '.out')
# 原子投递：先写 .tmp，再同卷重命名为 .ps1；worker 只认 .ps1，避免读到半截脚本
[IO.File]::WriteAllText($tmp, $Script, [Text.UTF8Encoding]::new($false))
[IO.File]::Move($tmp, $job)

$deadline = (Get-Date).AddSeconds($TimeoutSec)
while ((Get-Date) -lt $deadline) {
  if (Test-Path $result) {
    $text = [IO.File]::ReadAllText($result, [Text.UTF8Encoding]::new($false))
    Remove-Item $result -Force -ErrorAction SilentlyContinue
    Write-Output $text
    exit 0
  }
  Start-Sleep -Milliseconds 250
}
# 超时清理自己投递的 job，避免 worker 回来后执行陈旧脚本
Remove-Item $job -Force -ErrorAction SilentlyContinue
Remove-Item $tmp -Force -ErrorAction SilentlyContinue
Write-Output "TIMEOUT waiting for elevated worker"
exit 1
