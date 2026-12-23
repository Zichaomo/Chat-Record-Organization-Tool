const assert = require('node:assert/strict')
const { spawnSync } = require('node:child_process')
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')
const { DatabaseSync } = require('node:sqlite')

const original = path.resolve(__dirname, '../node_modules/weflow-cli/cli.cjs')
const patched = path.join(__dirname, 'deferred-output', 'cli.cjs')
const trace = path.resolve(__dirname, '../dot-weflow-startup-trace.cjs')
const tempRoot = fs.realpathSync(os.tmpdir())
const fixture = fs.mkdtempSync(path.join(tempRoot, 'weflow-deferred-output-'))
const fixtureProfile = path.join(fixture, 'profile')
const fakeAccount = 'wxid_fixture_owner'
const fakeTalker = 'wxid_fixture_target'
const configDir = path.join(fixtureProfile, '.weflow-cli')
const configFile = path.join(configDir, 'config.json')
const fixtureConfig = {
  dataVersion: '4.x', dbPath: fixture, wxid: fakeAccount, decryptKey: 'unused-for-plain-fixture',
}
const dbPath = path.join(fixture, fakeAccount, 'Msg', 'Multi', 'MSG0_decrypted.db')

function run(entry, args, outputRoot, env = {}) {
  const result = spawnSync(process.execPath, [
    '--require', path.join(fixture, 'fixture-profile.cjs'),
    '--require', trace,
    entry, ...args,
  ], {
    cwd: fixture,
    env: { ...process.env, WEFLOW_OUTPUT_DIR: outputRoot, ...env },
    encoding: 'utf8',
    timeout: 30_000,
  })
  assert.ifError(result.error)
  return result
}

function parseSuccess(result) {
  assert.equal(result.status, 0, result.stderr || result.stdout)
  return JSON.parse(result.stdout)
}

try {
  fs.mkdirSync(configDir, { recursive: true })
  fs.writeFileSync(configFile, JSON.stringify(fixtureConfig))
  fs.writeFileSync(path.join(fixture, 'fixture-profile.cjs'), [
    `require('node:os').homedir = () => ${JSON.stringify(fixtureProfile)}`,
    "require('node:module').syncBuiltinESMExports()",
  ].join('\n'))
  fs.mkdirSync(path.dirname(dbPath), { recursive: true })
  const db = new DatabaseSync(dbPath)
  db.exec('CREATE TABLE MSG (localId INTEGER, MsgSvrID INTEGER, Type INTEGER, SubType INTEGER, IsSender INTEGER, CreateTime INTEGER, StrTalker TEXT, StrContent TEXT, CompressContent BLOB, BytesExtra BLOB)')
  const insert = db.prepare('INSERT INTO MSG VALUES (?, ?, 1, 0, 0, ?, ?, ?, NULL, NULL)')
  for (let i = 1; i <= 6; i += 1) {
    insert.run(i, i, 1700000000 + i, fakeTalker, `synthetic message ${i}`)
  }
  insert.run(7, 7, 1700000007, 'wxid_fixture_other', 'synthetic other conversation')
  db.close()

  const invalidOutput = path.join(fixture, 'fixture-profile.cjs', 'output')
  const baseline = run(original, ['--version'], invalidOutput)
  assert.equal(baseline.status, 1)
  assert.match(baseline.stderr, /WEFLOW_STARTUP_TRACE_ERROR (ENOTDIR|ENOENT) mkdir CONFIGURED_OUTPUT/u)
  const version = run(patched, ['--version'], invalidOutput)
  assert.equal(version.status, 0, version.stderr)
  assert.equal(version.stdout.trim(), '1.28.0')
  const result = parseSuccess(run(patched, ['messages', fakeTalker, '-n', '5', '--json'], invalidOutput))
  assert.deepEqual(result.messages.map((message) => message.localId), [6, 5, 4, 3, 2])
  const ntOnly = run(patched, ['messages', fakeTalker, '-n', '5', '--json'], invalidOutput, { WEFLOW_DOT_NT_ONLY: '1' })
  assert.equal(ntOnly.status, 1)
  assert.equal(JSON.parse(ntOnly.stdout).failure.detail, 'WEFLOW_NT_READ_REQUIRED')
  fs.writeFileSync(configFile, JSON.stringify({
    ...fixtureConfig, ntDbPath: path.join(fixture, 'missing.db'), ntKey: 'fixture-key', ntSalt: 'fixture-salt',
  }))
  const missingNt = run(patched, ['messages', fakeTalker, '-n', '5', '--json'], invalidOutput, { WEFLOW_DOT_NT_ONLY: '1' })
  assert.equal(missingNt.status, 1)
  assert.match(missingNt.stderr, /^WEFLOW_NT_DIAGNOSTIC WEFLOW_NT_DATABASE_STAT_ENOENT$/mu)
  fs.writeFileSync(configFile, JSON.stringify(fixtureConfig))

  const configuredOutput = path.join(fixture, 'configured-output')
  const vault = parseSuccess(run(patched, ['vault', 'init', '--yes', '--json'], configuredOutput))
  assert.equal(vault.success, true)
  assert.ok(fs.existsSync(path.join(configuredOutput, 'wechat-vault', '.obsidian', 'app.json')))

  const cliExportDirectory = path.join(fixture, 'exported')
  const exportResult = parseSuccess(run(patched, ['export', fakeTalker, 'json', '-n', '5', '-o', cliExportDirectory, '--json'], invalidOutput))
  assert.equal(exportResult.success, true)
  const exported = JSON.parse(fs.readFileSync(path.join(cliExportDirectory, `${fakeTalker}_messages.json`), 'utf8'))
  assert.equal(exported.length, 5)
  assert.deepEqual(exported.map((message) => message.localId), [6, 5, 4, 3, 2])
  console.log('PASS: original startup failure, patched version/messages, NT guard, configured Vault path, JSON export')
} finally {
  const resolved = fs.realpathSync(fixture)
  if (path.dirname(resolved) === tempRoot && path.basename(resolved).startsWith('weflow-deferred-output-')) {
    fs.rmSync(resolved, { recursive: true, force: true })
  }
}
