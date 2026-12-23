const { spawnSync } = require('node:child_process')
const { randomUUID } = require('node:crypto')
const { mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } = require('node:fs')
const { delimiter, join } = require('node:path')

// Pilot scope: the previously verified private chat with 示例会话乙.
const talker = 'wxid_configure_me'
const outputDir = join(__dirname, '..', '..', '.local', 'dot-wechat')
const inbox = join(outputDir, 'inbox.json')
const day = 86_400
const chinaOffset = 8 * 3600
const pageSize = 200

function query(offset) {
  const cli = join(__dirname, 'node_modules', 'weflow-cli', 'cli.cjs')
  const env = {
    ...process.env,
    PATH: [join(__dirname, '.weflow-cli', 'venv', 'Scripts'), process.env.PATH].join(delimiter),
  }
  const result = spawnSync(process.execPath, [
    cli, 'messages', talker, '-n', String(pageSize), '-o', String(offset),
    '--json', '--non-interactive',
  ], { env, encoding: 'utf8', windowsHide: true, timeout: 60_000, maxBuffer: 32 * 1024 * 1024 })
  if (result.status !== 0) throw new Error('WEFLOW_READ_FAILED')

  const response = JSON.parse(result.stdout)
  if (response.success !== true || response.talker !== talker || !Array.isArray(response.messages)) {
    throw new Error('UNEXPECTED_RESULT')
  }
  return response.messages
}

function formatMessage(row) {
  if (!Number.isSafeInteger(row.createTime) || row.createTime <= 0) {
    throw new Error('INVALID_MESSAGE_TIME')
  }
  const serverId = String(row.serverId ?? '').trim()
  const id = serverId && serverId !== '0'
    ? `s:${serverId}`
    : `l:${row.localId}:${row.createTime}:${row.localType}:${row.isSend}`
  return {
    id,
    timestamp: row.createTime,
    direction: row.isSend === 1 ? 'sent' : row.isSend === 0 ? 'received' : 'unknown',
    type: row.localType,
    text: row.parsedContent || row.content || row.rawContent || '',
  }
}

function collectSince(since) {
  const rows = []
  let firstPageIds
  let previousTimestamp = Infinity
  for (let offset = 0; offset <= 1_000_000; offset += pageSize) {
    const page = query(offset).map(formatMessage)
    if (offset === 0) firstPageIds = page.map(({ id }) => id).join(',')
    for (const row of page) {
      if (row.timestamp > previousTimestamp) throw new Error('MESSAGES_CHANGED_DURING_READ')
      previousTimestamp = row.timestamp
      if (row.timestamp >= since) rows.push(row)
    }
    if (page.length < pageSize || previousTimestamp < since) {
      if (offset !== 0 && query(0).map(formatMessage).map(({ id }) => id).join(',') !== firstPageIds) {
        throw new Error('MESSAGES_CHANGED_DURING_READ')
      }
      return rows
    }
  }
  throw new Error('READ_LIMIT_EXCEEDED')
}

function readInbox() {
  try {
    const data = JSON.parse(readFileSync(inbox, 'utf8'))
    if (data.schema !== 'dot-wechat/v1' || !Array.isArray(data.messages) ||
        !Number.isSafeInteger(data.started_at) || !Number.isSafeInteger(data.checked_through)) {
      throw new Error('INVALID_INBOX')
    }
    return data
  } catch (error) {
    if (error.code === 'ENOENT') return null
    throw error
  }
}

function replaceInbox(data) {
  mkdirSync(outputDir, { recursive: true })
  const temp = join(outputDir, `${data.run_id}.tmp`)
  try {
    writeFileSync(temp, JSON.stringify(data, null, 2) + '\n', { encoding: 'utf8', flag: 'wx' })
    renameSync(temp, inbox)
  } finally {
    rmSync(temp, { force: true })
  }
}

function main() {
  const now = Math.floor(Date.now() / 1000)
  const today = Math.floor((now + chinaOffset) / day) * day - chinaOffset
  const prior = readInbox()
  const startedAt = Math.max(prior?.started_at ?? today, today - 6 * day)
  const since = Math.max(startedAt, (prior?.checked_through ?? today) - day)
  if (since > now) throw new Error('SYSTEM_CLOCK_MOVED_BACK')
  const incoming = collectSince(since)

  const messages = new Map()
  for (const row of [...(prior?.messages ?? []), ...incoming]) {
    if (row.timestamp >= startedAt && row.timestamp <= now) messages.set(row.id, row)
  }
  const sorted = [...messages.values()].sort((a, b) => a.timestamp - b.timestamp || a.id.localeCompare(b.id))
  const data = {
    schema: 'dot-wechat/v1',
    conversation: '示例会话乙',
    run_id: randomUUID(),
    started_at: startedAt,
    checked_through: now,
    last_success_at: new Date().toISOString(),
    messages: sorted,
  }
  if (readInbox()?.run_id !== prior?.run_id) throw new Error('INBOX_UPDATED_DURING_READ')
  replaceInbox(data)
  console.log(JSON.stringify({
    ok: true,
    run_id: data.run_id,
    last_success_at: data.last_success_at,
    today_count: sorted.filter((row) => row.timestamp >= today).length,
    total_count: sorted.length,
  }))
}

try {
  main()
} catch (error) {
  console.error(JSON.stringify({
    ok: false,
    reason: /^[A-Z_]+$/u.test(error.message) ? error.message : 'COLLECTION_FAILED',
  }))
  process.exitCode = 1
}
