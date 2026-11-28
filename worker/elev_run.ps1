param([int]$TimeoutSec = 120, [string]$ScriptFile)

$ErrorActionPreference = 'Continue'

# 结果文本以 UTF-8 送往 stdout：前端（Node）按 UTF-8 解码本进程输出，
# 若不显式设置，中文 Windows 会按 GBK 重新编码导致下游乱码。
try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch {}

# 队列根目录：优先 ELEV_DIR 环境变量，否则 %LOCALAPPDATA% 下的插件目录
$dir = if ($env:ELEV_DIR) { $env:ELEV_DIR } else { Join-Path $env:LOCALAPPDATA 'dsh-elevated-ps' }
$queue = Join-Path $dir 'queue'
$done = Join-Path $dir 'done'
New-Item -ItemType Directory -Path $queue,$done -Force | Out-Null

# 脚本内容：优先 -ScriptFile 文件，否则从 stdin 以 UTF-8 严格解码读取。
# 前端以 UTF-8 写入，中文 Windows 上默认按系统代码页解码会乱码，故显式指定。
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

# 任务自带有效期：首行写入 UTC ticks，worker 执行前校验，过期或缺失则跳过。
# 统一使用 UTC，避免夏令时/时区改动导致的静默错位。
$deadlineTicks = [DateTime]::UtcNow.AddSeconds($TimeoutSec).Ticks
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
# 超时：尽力删除自己的任务（若 worker 尚未取走则真正取消；已取走则由 deadline 校验兜底）
Remove-Item $job -Force -ErrorAction SilentlyContinue
Remove-Item $tmp -Force -ErrorAction SilentlyContinue
Write-Output 'STATUS=TIMEOUT'
Write-Output 'TIMEOUT waiting for elevated worker'
exit 1
