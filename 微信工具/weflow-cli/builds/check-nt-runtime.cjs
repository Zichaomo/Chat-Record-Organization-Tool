const { spawnSync } = require('node:child_process')
const { delimiter, resolve } = require('node:path')

async function main() {
  process.env.WEFLOW_DOT_NT_ONLY = '1'
  process.env.PYTHONDONTWRITEBYTECODE = '1'
  const venvBin = resolve(__dirname, '../.weflow-cli/venv/Scripts')
  process.env.Path = [venvBin, process.env.Path].filter(Boolean).join(delimiter)
  const { getPythonCommand } = await import('./deferred-output/dist/src/utils/python.js')
  const python = getPythonCommand()
  const child = spawnSync(python, ['-B', '-c', 'import sqlcipher3'], {
    stdio: 'ignore',
    windowsHide: true,
    timeout: 15_000,
  })
  const code = child.error?.code
  const syscall = child.error?.syscall?.split(' ')[0]
  console.log(JSON.stringify({
    step: 'python_sqlcipher_import',
    exit_code: child.status,
    code: /^(E[A-Z0-9_]+|UNKNOWN)$/.test(code) ? code : null,
    syscall: syscall === 'spawnSync' ? syscall : null,
  }))
  process.exitCode = child.status === 0 ? 0 : 1
}

main().catch(() => {
  console.log(JSON.stringify({ step: 'python_discovery', exit_code: 1, code: 'PYTHON_DISCOVERY_FAILED' }))
  process.exitCode = 1
})
