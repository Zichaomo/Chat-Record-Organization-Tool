const { homedir, tmpdir } = require('node:os')
const { dirname, isAbsolute, join, relative, resolve } = require('node:path')

const allowedCodes = /^(?:EPERM|EACCES|ENOENT|ENOTDIR|ERR_[A-Z0-9_]+)$/u
const allowedSyscalls = /^(?:uv_[a-z0-9_]+|[a-z][a-z0-9_]{1,30})$/u

function within(root, target) {
  const difference = relative(resolve(root), resolve(target))
  return difference === '' || (!isAbsolute(difference) && difference.split(/[\\/]/u)[0] !== '..')
}

function identifyResource(target) {
  if (typeof target !== 'string') return 'UNKNOWN'
  const homeOutput = join(homedir(), '.weflow-cli', 'output')
  const packageDirectory = dirname(process.argv[1] || __filename)
  if (process.env.WEFLOW_OUTPUT_DIR && within(process.env.WEFLOW_OUTPUT_DIR, target)) {
    return 'CONFIGURED_OUTPUT'
  }
  if (within(homeOutput, target)) return 'USER_OUTPUT'
  if (within(join(packageDirectory, 'output'), target)) return 'PACKAGE_OUTPUT'
  if (within(join(homedir(), '.weflow-cli'), target)) return 'USER_CONFIG'
  if (within(tmpdir(), target)) return 'SYSTEM_TEMP'
  if (within(packageDirectory, target)) return 'CLI_PACKAGE'
  return 'OTHER_PATH'
}

process.stderr.write('WEFLOW_STARTUP_TRACE_READY\n')
process.on('uncaughtExceptionMonitor', (error) => {
  const code = allowedCodes.test(error?.code) ? error.code : 'UNKNOWN'
  const syscall = allowedSyscalls.test(error?.syscall) ? error.syscall : 'UNKNOWN'
  process.stderr.write(`WEFLOW_STARTUP_TRACE_ERROR ${code} ${syscall} ${identifyResource(error?.path)}\n`)
})
