/**
 * Host tool plugin: elevated_ps
 *
 * Exposes a model-facing tool that runs a PowerShell 7 script through a
 * persistent elevated worker (file-queue IPC). The DSH process stays
 * non-elevated; a hidden high-integrity worker executes the payload and
 * returns its output. All paths resolve relative to this plugin's own
 * directory, so the bundle is portable across machines.
 *
 * Security notes:
 *  - The script is delivered to elev_run.ps1 over stdin, never as a command
 *    line argument (avoids ENAMETOOLONG and process-list disclosure).
 *  - The worker holds a named Mutex so only one elevated instance runs.
 *  - Results are written atomically by the worker.
 */
import { spawn } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { dirname, join } from 'node:path'
import { homedir } from 'node:os'

const PLUGIN_DIR = dirname(fileURLToPath(import.meta.url))
const WORKER_DIR = join(PLUGIN_DIR, 'worker')

export const name = 'elevated-ps'
export const inject = ['tools']

const DEFAULTS = {
  elevRunPath: join(WORKER_DIR, 'elev_run.ps1'),
  elevBootPath: join(WORKER_DIR, 'elev_boot.ps1'),
  pwshPath: 'C:\\Program Files\\PowerShell\\7\\pwsh.exe',
  elevDir: join(homedir(), 'AppData', 'Local', 'dsh-elevated-ps'),
  timeoutMs: 120000,
}
const MAX_TIMEOUT_SEC = 600

function resolveConfig(config) {
  const pick = (key) => typeof config[key] === 'string' && config[key] ? config[key] : DEFAULTS[key]
  const tm = typeof config.timeoutMs === 'number' && config.timeoutMs > 0 ? config.timeoutMs : DEFAULTS.timeoutMs
  return {
    elevRunPath: pick('elevRunPath'),
    elevBootPath: pick('elevBootPath'),
    pwshPath: pick('pwshPath'),
    elevDir: pick('elevDir'),
    timeoutMs: tm,
  }
}

const PARAMETERS_SCHEMA = {
  type: 'object',
  properties: {
    description: {
      type: 'string',
      description: 'Clear, concise description of what this script does in active voice (shown in the UI).',
    },
    script: {
      type: 'string',
      description: 'The PowerShell 7 script text to execute as administrator.',
    },
    timeoutSec: {
      type: 'number',
      description: `Seconds to wait for the elevated worker. Defaults to 120, capped at ${MAX_TIMEOUT_SEC}.`,
    },
  },
  required: ['description', 'script'],
}

const OUTPUT_SCHEMA = {
  type: 'object',
  additionalProperties: false,
  properties: {
    output: { type: 'string' },
    error: { type: 'string' },
  },
}

/** Run a ps1 file with args; optionally feed scriptText over stdin. Resolves with {stdout, stderr, code}. */
function runPs(cfg, scriptFile, args, scriptText, timeoutMs) {
  return new Promise((resolve, reject) => {
    const child = spawn(cfg.pwshPath, [
      '-NoLogo', '-NoProfile', '-NonInteractive',
      '-ExecutionPolicy', 'Bypass', '-File', scriptFile, ...args,
    ], {
      windowsHide: true,
      env: { ...process.env, ELEV_DIR: cfg.elevDir, ELEV_PWSH: cfg.pwshPath },
    })
    let stdout = '', stderr = '', done = false
    const timer = setTimeout(() => {
      if (done) return
      done = true
      child.kill()
      const e = new Error('process timed out')
      e.code = 'ETIMEDOUT'
      reject(e)
    }, timeoutMs)
    child.stdout.on('data', (d) => { stdout += d })
    child.stderr.on('data', (d) => { stderr += d })
    child.on('error', (e) => { if (!done) { done = true; clearTimeout(timer); reject(e) } })
    child.on('close', (code) => {
      if (done) return
      done = true
      clearTimeout(timer)
      resolve({ stdout, stderr, code })
    })
    if (scriptText !== undefined) {
      child.stdin.write(scriptText, 'utf8')
    }
    child.stdin.end()
  })
}

export function apply(ctx, config = {}) {
  const cfg = resolveConfig(config)

  async function ensureWorker() {
    // Lightweight probe first: a harmless PING over stdin. Only boot if it fails.
    try {
      const probe = await runPs(cfg, cfg.elevRunPath, ['-TimeoutSec', '3'], '"PING_" + $PID', 8000)
      if (/PING_\d+/.test(probe.stdout || '')) return { ok: true }
    } catch { /* worker not ready; boot below */ }
    try {
      const boot = await runPs(cfg, cfg.elevBootPath, [], undefined, 45000)
      if (/WORKER_READY|WORKER_ALREADY_RUNNING/.test(boot.stdout || '')) return { ok: true }
      // Do not echo full paths from the boot output back to the model.
      return { ok: false, detail: (boot.stdout || '').split('\n')[0].trim() || 'boot produced no confirmation' }
    } catch (err) {
      return { ok: false, detail: `boot failed (${err.code || 'error'})` }
    }
  }

  const tool = {
    name: 'elevated_ps',
    description:
      'Run a PowerShell 7 script with administrator privileges through the persistent elevated worker. '
      + 'The DSH process stays non-elevated; a hidden high-integrity worker executes the script and returns stdout/stderr. '
      + 'If the worker is not running it is started automatically (a single UAC prompt may appear). '
      + 'Use this only when a task genuinely needs admin rights. Returns the worker output including an EXIT=<code> line. '
      + 'Keep scripts bounded; long-running work should be backgrounded inside the script itself.',
    parameters: PARAMETERS_SCHEMA,
    output: {
      schema: OUTPUT_SCHEMA,
      render: (_args, value) => [{
        type: 'text',
        text: value.error ? `Error: ${value.error}\n${value.output || ''}` : (value.output || '(no output)'),
      }],
    },
    async execute(args) {
      const script = args.script
      if (typeof script !== 'string' || script.trim().length === 0) {
        throw new Error('invalid arguments: script must be a non-empty string')
      }
      const requested = typeof args.timeoutSec === 'number' && args.timeoutSec > 0
        ? args.timeoutSec
        : Math.ceil(cfg.timeoutMs / 1000)
      const timeoutSec = Math.min(Math.ceil(requested), MAX_TIMEOUT_SEC)

      const boot = await ensureWorker()
      if (!boot.ok) {
        return { output: '', error: `elevated worker unavailable: ${boot.detail}` }
      }

      try {
        // Script goes over stdin; -Script no longer exists on the command line.
        const { stdout, stderr } = await runPs(cfg, cfg.elevRunPath, ['-TimeoutSec', String(timeoutSec)], script, (timeoutSec + 10) * 1000)
        const combined = `${stdout || ''}${stderr ? `\n[stderr]\n${stderr}` : ''}`.trimEnd()
        return { output: combined }
      } catch (err) {
        if (err.code === 'ETIMEDOUT') {
          return { output: '', error: `timed out after ${timeoutSec}s waiting for the elevated worker` }
        }
        return { output: '', error: `elevated worker invocation failed (${err.code || 'error'})` }
      }
    },
  }

  ctx.tools.register(tool)
}
