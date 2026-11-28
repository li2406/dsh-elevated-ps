param([int]$TimeoutSec = 120, [string]$ScriptFile)

$ErrorActionPreference = 'Continue'
# stdin 在中文 Windows 上默认按系统代码页（GBK/936）解码，而前端以 UTF-8 写入。
# 用 StreamReader 显式指定 UTF-8 读取，避免中文脚本内容乱码。
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

# 队列根目录：优先 ELEV_DIR 环境变量，否则脚本所在目录的 .elev 子目录
$dir = if ($env:ELEV_DIR) { $env:ELEV_DIR } else { Join-Path $PSScriptRoot '.elev' }
$queue = Join-Path $dir 'queue'
$done = Join-Path $dir 'done'
New-Item -ItemType Directory -Path $queue,$done -Force | Out-Null

# 脚本内容：优先 -ScriptFile 文件，否则从 stdin 以 UTF-8 读取
if ($ScriptFile -and (Test-Path -LiteralPath $ScriptFile)) {
  $Script = Get-Content -LiteralPath $ScriptFile -Raw -Encoding UTF8
} else {
  $stdinStream = [Console]::OpenStandardInput()
  $reader = New-Object System.IO.StreamReader($stdinStream, [Text.UTF8Encoding]::new($false), $true)
  $Script = $reader.ReadToEnd()
  $reader.Dispose()
}
if ([string]::IsNullOrWhiteSpace($Script)) { Write-Output 'ERROR: empty script'; exit 2 }

$id = [guid]::NewGuid().ToString('N')
$tmp = Join-Path $queue ($id + '.tmp')
$job = Join-Path $queue ($id + '.ps1')
$result = Join-Path $done ($id + '.out')

# 任务自带有效期：首行写入 deadline ticks，worker 执行前校验，过期则跳过。
# 这样调用方收到 TIMEOUT 后，任务不会被 worker 在之后（甚至重启后）偷偷执行。
$deadlineTicks = (Get-Date).AddSeconds($TimeoutSec).Ticks
$body = "#@deadline=$deadlineTicks`n" + $Script

# 原子投递：先写 .tmp，再同卷重命名为 .ps1；worker 只认 .ps1，避免读到半截脚本
[IO.File]::WriteAllText($tmp, $body, [Text.UTF8Encoding]::new($false))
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
# 超时：尽力删除自己的任务（若 worker 尚未取走则真正取消；已取走则靠 deadline 校验兜底）
Remove-Item $job -Force -ErrorAction SilentlyContinue
Remove-Item $tmp -Force -ErrorAction SilentlyContinue
Write-Output "TIMEOUT waiting for elevated worker"
exit 1
