const { statSync } = require('node:fs')
const { homedir } = require('node:os')
const { join } = require('node:path')
const { configService } = require('./deferred-output/dist/src/services/configService.js')

function fileStatus(file) {
  if (!file) return 'UNSET'
  try {
    return statSync(file).isFile() ? 'PRESENT' : 'NOT_A_FILE'
  } catch (error) {
    return ['ENOENT', 'ENOTDIR', 'EPERM', 'EACCES'].includes(error.code) ? error.code : 'UNKNOWN'
  }
}

const databaseRoot = configService.get('dbPath')
const ntDatabase = configService.get('ntDbPath')
const currentVersion = configService.get('dataVersion')
const legacyDirectory = databaseRoot && join(databaseRoot, configService.get('wxid') || '', 'Msg', 'Multi')
console.log(JSON.stringify({
  config_file: fileStatus(join(homedir(), '.weflow-cli', 'config.json')),
  configured: configService.isConfigured(),
  data_version: ['3.x', '4.x'].includes(currentVersion) ? currentVersion : 'AUTO',
  database_root_configured: Boolean(databaseRoot),
  nt_database: fileStatus(ntDatabase),
  legacy_plain_database: fileStatus(legacyDirectory && join(legacyDirectory, 'MSG0_decrypted.db')),
  legacy_encrypted_database: fileStatus(legacyDirectory && join(legacyDirectory, 'MSG0.db')),
  decrypted_cache_enabled: process.env.WEFLOW_CACHE_ENABLED === '1',
}))
