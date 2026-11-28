/**
 * Host tool plugin: elevated_ps
 *
 * Runs a PowerShell 7 script through a persistent elevated worker over a file
 * queue. The DSH process stays non-elevated; a hidden high-integrity worker
 * executes the payload and returns its output.
 *
 * Liveness is judged by a heartbeat file the worker refreshes each loop, never
 * by submitting a probe *job*: a busy worker must not be mistaken for a dead
 * one, which would otherwise trigger a redundant UAC prompt.
 */
import { spawn } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { dirname, join } from 'node:path'
import { homedir } from 'node:os'
import { statSync } from 'node:fs'

const PLUGIN_DIR = dirname(fileURLToPath(import.meta.url))
const WORKER_DIR = join(PLUGIN_DIR, 'worker')

export const name = 'elevated-ps'
export const inject = ['tools']

// Prefer the real LOCALAPPDATA (domain redirection, OneDrive takeover) and only
// fall back to a homedir guess when the variable is absent.
const LOCAL_APP_DATA = process.env.LOCALAPPDATA || join(homedir(), 'AppData', 'Local')

const DEFAULTS = {
  elevRunPath: join(WORKER_DIR, 'elev_run.ps1'),
  elevBootPath: join(WORKER_DIR, 'elev_boot.ps1'),
  pwshPath: 'C:\\Program Files\\PowerShell\\7\\pwsh.exe',
  elevDir: join(LOCAL_APP_DATA, 'dsh-elevated-ps'),
  timeoutMs: 120000,
}
const MAX_TIMEOUT_SEC = 600
const HEARTBEAT_FRESH_MS = 10000

function resolveConfig(config) {
  const cfg = config || {}
  const pick = (key) => typeof cfg[key] === 'string' && cfg[key] ? cfg[key] : DEFAULTS[key]
  const tm = typeof cfg.timeoutMs === 'number' && cfg.timeoutMs > 0 ? cfg.timeoutMs : DEFAULTS.timeoutMs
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
    exitCode: { type: 'number' },
    truncated: { type: 'boolean' },
    error: { type: 'string' },
  },
}

/** Run a ps1 with args; optionally feed scriptText on stdin. Resolves {stdout, stderr, code}. */
function runPs(cfg, scriptFile, args, scriptText, timeoutMs) {
  return new Promise((resolve, reject) => {
    const child = spawn(cfg.pwshPath, [
      '-NoLogo', '-NoProfile', '-NonInteractive',
      '-ExecutionPolicy', 'Bypass', '-File', scriptFile, ...args,
    ], {
      windowsHide: true,
      env: {
        ...process.env,
        ELEV_DIR: cfg.elevDir,
        ELEV_PWSH: cfg.pwshPath,
        // The worker only hardens ACLs for a trusted root; a custom elevDir is
        // authorized here so a configured path is not silently rejected.
        ELEV_TRUSTED_ROOT: cfg.elevDir,
      },
    })
    let stdout = '', stderr = '', done = false
    const finish = (fn, value) => { if (!done) { done = true; clearTimeout(timer); fn(value) } }
    const timer = setTimeout(() => {
      if (done) return
      done = true
      child.kill()
      const e = new Error('process timed out'); e.code = 'ETIMEDOUT'
      reject(e)
    }, timeoutMs)
    child.stdout.on('data', (d) => { stdout += d })
    child.stderr.on('data', (d) => { stderr += d })
    // A child that exits before consuming stdin raises EPIPE here; without a
    // listener that 'error' event would terminate the whole Harness process.
    child.stdin.on('error', () => {})
    child.on('error', (e) => finish(reject, e))
    child.on('close', (code) => finish(resolve, { stdout, stderr, code }))
    if (scriptText !== undefined) child.stdin.write(scriptText, 'utf8')
    child.stdin.end()
  })
}

export function apply(ctx, config = {}) {
  const cfg = resolveConfig(config)
  // Reuse one boot attempt across concurrent callers so two parallel calls
  // cannot each launch an elevated worker.
  let inflightBoot = null

  function workerAlive() {
    const hb = join(cfg.elevDir, 'worker.heartbeat')
    try {
      const age = Date.now() - statSync(hb).mtimeMs
      return age >= 0 && age < HEARTBEAT_FRESH_MS
    } catch { return false }
  }

  function bootOnce() {
    if (inflightBoot) return inflightBoot
    inflightBoot = (async () => {
      try {
        const boot = await runPs(cfg, cfg.elevBootPath, [], undefined, 45000)
        const text = `${boot.stdout || ''}${boot.stderr || ''}`
        if (/WORKER_READY|WORKER_ALREADY_RUNNING/.test(text)) return { ok: true }
        // Report the first real ERROR line, not the constant "WORKER_DOWN" banner.
        const errLine = (text.match(/^ERROR[: ].*$/m) || [])[0]
        return { ok: false, detail: (errLine || text.trim().split('\n').pop() || 'boot produced no confirmation').trim() }
      } catch (err) {
        return { ok: false, detail: `boot failed (${err.code || 'error'})` }
      } finally {
        setTimeout(() => { inflightBoot = null }, 3000)
      }
    })()
    return inflightBoot
  }

  /** Deliver one job, booting once if the worker looks dead. */
  async function submit(script, timeoutSec) {
    const run = () => runPs(cfg, cfg.elevRunPath, ['-TimeoutSec', String(timeoutSec)], script, (timeoutSec + 10) * 1000)
    let first = await run()
    let body = `${first.stdout || ''}${first.stderr ? `\n[stderr]\n${first.stderr}` : ''}`
    const timedOut = /^STATUS=TIMEOUT$/m.test(first.stdout || '') || /^TIMEOUT waiting for elevated worker/m.test(first.stdout || '')
    if (timedOut && !workerAlive()) {
      const boot = await bootOnce()
      if (!boot.ok) return { output: body.trimEnd(), error: `elevated worker unavailable: ${boot.detail}` }
      first = await run()
      body = `${first.stdout || ''}${first.stderr ? `\n[stderr]\n${first.stderr}` : ''}`
    }
    const m = body.match(/^EXIT=(-?\d+)/m)
    const exitCode = m ? Number(m[1]) : undefined
    const truncated = /<<<TRUNCATED \d+ lines>>>/.test(body)
    const output = body.trimEnd()

    // A timeout or an expired job is not a success: surface it as an error so the
    // model does not read a bare output string as a completed run.
    if (/^STATUS=TIMEOUT$/m.test(body)) {
      return {
        output,
        ...(exitCode !== undefined ? { exitCode } : {}),
        error: `timed out after ${timeoutSec}s; the job was not completed (an already-running script cannot be recalled)`,
      }
    }
    if (/^EXIT=SKIPPED_EXPIRED$/m.test(body)) {
      return { output, error: 'job expired before the worker could run it, so it was dropped rather than executed' }
    }
    return { output, ...(exitCode !== undefined ? { exitCode } : {}), truncated }
  }

  const tool = {
    name: 'elevated_ps',
    description:
      'Run a PowerShell 7 script with administrator privileges through the persistent elevated worker. '
      + 'The DSH process stays non-elevated; a hidden high-integrity worker executes the script and returns stdout/stderr. '
      + 'If the worker is not running it is started automatically (a single UAC prompt may appear). '
      + 'Use this only when a task genuinely needs admin rights. Returns the worker output including an EXIT=<code> line. '
      + 'A script that exceeds its timeout may still be running; expired jobs are dropped rather than executed late. '
      + 'Keep scripts bounded; background long work inside the script itself.',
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
      // Accept a numeric string too: a model may send "60".
      const raw = Number(args.timeoutSec)
      const requested = Number.isFinite(raw) && raw > 0 ? raw : cfg.timeoutMs / 1000
      const timeoutSec = Math.min(Math.ceil(requested), MAX_TIMEOUT_SEC)

      try {
        return await submit(script, timeoutSec)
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
