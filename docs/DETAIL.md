# Elevated PowerShell (`elevated_ps`)

A tool that runs PowerShell 7 scripts with administrator privileges through a persistent hidden worker, while DeepSeek Harness itself keeps running as a normal process.

## How it works

1. The tool calls `elev_run.ps1`, which atomically drops the script into `%LOCALAPPDATA%\\dsh-elevated-ps\\queue/<guid>.ps1` under the user profile.
2. A persistent, hidden, high-integrity PowerShell worker picks up the job, runs it in a fresh PowerShell 7 process, and writes the result to `%LOCALAPPDATA%\\dsh-elevated-ps\\done/<guid>.out`.
3. The tool polls that file and returns the output, including an `EXIT=<code>` line.

If the worker is not running, the first tool call starts it automatically through `elev_boot.ps1`; a single UAC prompt appears, which the user must accept.

## Usage

Ask for any task that needs administrator rights; the model will call `elevated_ps` with:

- `description` — a short active-voice label shown in the UI.
- `script` — the PowerShell 7 script to run as administrator.
- `timeoutSec` — optional wait time in seconds (default 120).

The queue directory's ACL is hardened (only the current user, Administrators and SYSTEM may write), scripts are delivered atomically, and oversized output is capped at the first 1000 plus last 200 lines.

## Requirements

Windows with PowerShell 7 installed (`C:\Program Files\PowerShell\7\pwsh.exe` by default) and an account that can elevate via UAC.

## Limitations

- The worker handles one job at a time; background long work inside the script with `Start-Job` / `Start-Process`.
- After reboot or sign-out the worker is gone and the next call restarts it (UAC).
- Windows only.
