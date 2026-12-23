const { spawnSync } = require('node:child_process')
const { randomUUID } = require('node:crypto')
const { mkdirSync, renameSync, rmSync, writeFileSync } = require('node:fs')
const { join } = require('node:path')

const output = join(__dirname, '..', '..', '.local', 'dot-wechat')

function run(executable, args) {
  const result = spawnSync(executable, args, {
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 1024 * 1024,
  })
  const exitCode = result.status ?? 1
  try {
    const summary = JSON.parse(result.stdout)
    if (typeof summary.ok !== 'boolean' || (exitCode === 0) !== summary.ok) {
      throw new Error('INCONSISTENT_RESULT')
    }
    return { ...summary, exit_code: exitCode }
  } catch {
    return { ok: false, exit_code: exitCode || 1, reason: 'COLLECTOR_RESULT_UNAVAILABLE' }
  }
}

function main() {
  const started = Date.now()
  const single = run(process.execPath, [join(__dirname, 'dot-wechat-collect-single.cjs')])
  const python = join(__dirname, '.weflow-cli', 'venv', 'Scripts', 'python.exe')
  const all = run(python, [
    '-I', '-B', '-X', 'utf8', join(__dirname, 'dot-wechat-collect-all.py'),
    '--through', String(Math.floor(started / 1000)),
  ])
  const finished = Date.now()
  const report = {
    started_at: new Date(started).toISOString(),
    finished_at: new Date(finished).toISOString(),
    elapsed_ms: finished - started,
    exit_code: single.ok && all.ok ? 0 : 1,
    single,
    all,
  }
  mkdirSync(output, { recursive: true })
  const temp = join(output, `collector-run-${randomUUID()}.tmp`)
  try {
    writeFileSync(temp, JSON.stringify(report) + '\n', { encoding: 'utf8', flag: 'wx' })
    renameSync(temp, join(output, 'collector-run.json'))
  } finally {
    rmSync(temp, { force: true })
  }
  console.log(JSON.stringify(report))
  return report.exit_code
}

try {
  process.exitCode = main()
} catch {
  console.error(JSON.stringify({ ok: false, reason: 'COLLECTOR_RUN_FAILED' }))
  process.exitCode = 1
}
