/**
 * Host tool plugin: elevated_ps
 *
 * Exposes a model-facing tool that runs a PowerShell 7 script through a
 * persistent elevated worker (file-queue IPC). The DSH process stays
 * non-elevated; a hidden high-integrity worker executes the payload and
 * returns its output. All paths resolve relative to this plugin's own
 * directory, so the bundle is portable across machines.
 */
import { execFile } from 'node:child_process'
import { promisify } from 'node:util'
import { fileURLToPath } from 'node:url'
import { dirname, join } from 'node:path'
import { homedir } from 'node:os'

const execFileAsync = promisify(execFile)
const PLUGIN_DIR = dirname(fileURLToPath(import.meta.url))
const WORKER_DIR = join(PLUGIN_DIR, 'worker')

export const name = 'elevated-ps'
export const inject = ['tools']

// Values consumed in apply() with built-in defaults; no schemastery Config export
// is declared on purpose (a plain object would be probed for .validate()).
const DEFAULTS = {
  elevRunPath: join(WORKER_DIR, 'elev_run.ps1'),
  elevBootPath: join(WORKER_DIR, 'elev_boot.ps1'),
  pwshPath: 'C:\\Program Files\\PowerShell\\7\\pwsh.exe',
  // Queue root lives in the user profile so it is writable even when the
  // plugin itself is installed under a read-only location.
  elevDir: join(homedir(), 'AppData', 'Local', 'dsh-elevated-ps'),
  timeoutMs: 120000,
}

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

// Raw JSON Schema subset enforced by ToolsService.register().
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
      description: 'Seconds to wait for the elevated worker. Defaults to 120. Increase for longer scripts.',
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

function runPs(cfg, scriptArgs, extraEnv, timeoutMs) {
  return execFileAsync(cfg.pwshPath, [
    '-NoLogo', '-NoProfile', '-NonInteractive',
    ...scriptArgs,
  ], {
    timeout: timeoutMs,
    maxBuffer: 8 * 1024 * 1024,
    windowsHide: true,
    env: { ...process.env, ...extraEnv },
  })
}

export function apply(ctx, config = {}) {
  const cfg = resolveConfig(config)
  // Every child process shares the same queue root.
  const env = { ELEV_DIR: cfg.elevDir, ELEV_PWSH: cfg.pwshPath }

  async function ensureWorker() {
    // Probe with a 3s call; if it answers, the worker is alive.
    try {
      const probe = await runPs(cfg, ['-File', cfg.elevRunPath, '-Script', '"PING_" + $PID', '-TimeoutSec', '3'], env, 8000)
      if (/PING_\d+/.test(probe.stdout || '')) return { ok: true }
    } catch { /* fall through to boot */ }
    // Worker down: launch it via the boot script (shows one UAC prompt),
    // waiting up to 40s for it to become ready.
    try {
      const boot = await runPs(cfg, ['-File', cfg.elevBootPath], env, 45000)
      if (/WORKER_READY|WORKER_ALREADY_RUNNING/.test(boot.stdout || '')) return { ok: true }
      return { ok: false, detail: (boot.stdout || boot.stderr || 'boot produced no confirmation').trim() }
    } catch (err) {
      return { ok: false, detail: `boot failed: ${err.message}` }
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
      const timeoutSec = typeof args.timeoutSec === 'number' && args.timeoutSec > 0
        ? args.timeoutSec
        : Math.ceil(cfg.timeoutMs / 1000)

      const boot = await ensureWorker()
      if (!boot.ok) {
        return { output: '', error: `elevated worker unavailable: ${boot.detail}` }
      }

      try {
        const { stdout, stderr } = await runPs(cfg, [
          '-File', cfg.elevRunPath,
          '-Script', script,
          '-TimeoutSec', String(timeoutSec),
        ], env, (timeoutSec + 10) * 1000)
        const combined = `${stdout || ''}${stderr ? `\n[stderr]\n${stderr}` : ''}`.trimEnd()
        return { output: combined }
      } catch (err) {
        const out = `${err.stdout || ''}${err.stderr ? `\n[stderr]\n${err.stderr}` : ''}`.trimEnd()
        if (err.killed || err.code === 'ETIMEDOUT') {
          return { output: out, error: `timed out after ${timeoutSec}s waiting for the elevated worker` }
        }
        return { output: out, error: `elevated worker invocation failed: ${err.message}` }
      }
    },
  }

  ctx.tools.register(tool)
}
