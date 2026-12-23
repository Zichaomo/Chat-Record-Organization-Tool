const { spawnSync } = require('node:child_process')
const { randomUUID } = require('node:crypto')
const { closeSync, openSync } = require('node:fs')
const { homedir, userInfo } = require('node:os')
const { delimiter, join } = require('node:path')

const cli = join(__dirname, 'node_modules', 'weflow-cli', 'cli.cjs')
const env = {
  ...process.env,
  PATH: [join(__dirname, '.weflow-cli', 'venv', 'Scripts'), process.env.PATH].join(delimiter),
}

function check(operation) {
  try {
    operation()
    return { ok: true }
  } catch (error) {
    const codes = ['EPERM', 'EACCES', 'ENOENT', 'ETIMEDOUT']
    return {
      ok: false,
      code: codes.includes(error.code) ? error.code : 'OTHER',
      syscall: error.syscall === 'uv_os_get_passwd' ? error.syscall : undefined,
    }
  }
}

function runCli(args, summarize) {
  const result = spawnSync(process.execPath, [cli, ...args], {
    encoding: 'utf8',
    env,
    timeout: 60_000,
    windowsHide: true,
  })
  const text = [result.error?.message, result.stderr, result.stdout].filter(Boolean).join('\n')
  const code = text.match(/\b(EPERM|EACCES|ENOENT|ETIMEDOUT)\b/u)?.[1]
  const operation = text.match(/\b(uv_os_get_passwd|spawnSync|spawn|mkdir|open)\b/u)?.[1]
  const failure = {
    ok: false,
    exit_code: result.status,
    reason: code || (/4\.x 配置不完整|未完成初始化/u.test(text) ? 'CONFIG_INCOMPLETE' : 'CLI_FAILED'),
    operation,
    launch_denied: ['EPERM', 'EACCES'].includes(result.error?.code),
  }
  if (result.status !== 0) return failure
  try {
    return { exit_code: 0, ...summarize(result.stdout) }
  } catch {
    return { ...failure, reason: 'INVALID_OUTPUT' }
  }
}

const report = {
  run_id: randomUUID(),
  checked_at: new Date().toISOString(),
  windows: process.platform === 'win32',
  user_info: check(userInfo),
  config_open: check(() => closeSync(openSync(join(homedir(), '.weflow-cli', 'config.json'), 'r'))),
  version: runCli(['--version'], (stdout) => ({ ok: /^\d+\.\d+\.\d+$/u.test(stdout.trim()) })),
}
if (report.version.ok) {
  report.config_status = runCli(['config', 'show', '--json'], (stdout) => {
    const config = JSON.parse(stdout)
    return {
      ok: config.success === true,
      initialized: config.initialized === true,
      message_configured: config.databases?.messageConfigured === true,
    }
  })
  report.messages = runCli(
    ['messages', '示例会话甲', '-n', '5', '--json', '--non-interactive'],
    (stdout) => {
      const response = JSON.parse(stdout)
      const count = Array.isArray(response.messages) ? response.messages.length : 0
      return { ok: response.success === true && count === 5, count }
    },
  )
}
console.log(JSON.stringify(report))

// Dot may retain only the command's exit code in its task history.
if (!report.user_info.ok) process.exitCode = 21
else if (!report.config_open.ok) process.exitCode = 22
else if (report.version.launch_denied) process.exitCode = 29
else if (!report.version.ok) process.exitCode = 23
else if (!report.config_status.ok) process.exitCode = 24
else if (report.messages.reason === 'EPERM' && report.messages.operation === 'uv_os_get_passwd') process.exitCode = 25
else if (['EPERM', 'EACCES'].includes(report.messages.reason)) process.exitCode = 26
else if (!report.messages.ok && !report.config_status.message_configured) process.exitCode = 27
else if (!report.messages.ok) process.exitCode = 28
