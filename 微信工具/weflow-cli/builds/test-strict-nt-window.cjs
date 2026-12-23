const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { Command } = require('../node_modules/commander');

const dist = path.join(__dirname, 'deferred-output', 'dist');
const logs = [];
const warnings = [];
const programProcess = { env: { WEFLOW_DOT_NT_ONLY: '1' }, exitCode: 0 };
const context = vm.createContext({
    process: programProcess,
    console: { log: value => logs.push(value), error: value => warnings.push(value) },
});
const modules = new Map();
const unexpected = () => { throw new Error('Unexpected dependency call'); };
const configService = { isConfigured: () => true, get: () => '' };

function mocked(name, values) {
    return new vm.SyntheticModule(Object.keys(values), function () {
        for (const [key, value] of Object.entries(values)) this.setExport(key, value);
    }, { context, identifier: name });
}

const mocks = {
    chalk: { default: {} },
    path: { join: path.join },
    fs: { existsSync: unexpected, statSync: unexpected, openSync: unexpected, readSync: unexpected, closeSync: unexpected },
    crypto: { default: {} },
    child_process: { execFile: unexpected },
    util: { promisify: () => unexpected },
    'wcdbCore.js': { WcdbCore: class {} },
    'sqlcipherCore.js': { SqlcipherCore: class {} },
    'python.js': { getPythonCommand: unexpected },
    'pythonProcessEnv.js': { createPythonProcessEnv: unexpected, safeSubprocessError: unexpected },
    'packageRoot.js': { resolvePackageRoot: unexpected },
    'configService.js': { configService },
    'cliShared.js': { resolveTalker: unexpected },
};

function getModule(identifier) {
    if (modules.has(identifier)) return modules.get(identifier);
    const fake = mocks[path.basename(identifier)];
    const module = fake
        ? mocked(identifier, fake)
        : new vm.SourceTextModule(fs.readFileSync(identifier, 'utf8'), { context, identifier });
    modules.set(identifier, module);
    return module;
}

async function load(file) {
    const module = getModule(path.join(dist, file));
    if (module.status === 'unlinked') {
        await module.link((specifier, parent) =>
            getModule(specifier.startsWith('.') ? path.resolve(path.dirname(parent.identifier), specifier) : specifier));
    }
    if (module.status !== 'evaluated') await module.evaluate();
    return module.namespace;
}

async function main() {
    const { registerMessagesCommands } = await load('bin/commands/messages.js');
    const { chatService } = await load('src/services/chatService.js');
    const { NtCore } = await load('src/core/ntCore.js');
    const talker = 'wxid_fixture';
    const one = { createTime: 101, parsedContent: '中文合成消息' };
    const two = { createTime: 105, parsedContent: '第二条' };
    const report = {
        scanned: 2, opened: 2, failed: 0,
        items: [{ opened: true, reason: null }, { opened: true, reason: null }],
    };
    const ntCore = new NtCore('', '', '');
    let pythonCalls = 0;
    let connection = { success: true };
    let pythonResult;
    ntCore.callPython = async (args, secrets) => {
        pythonCalls++;
        assert.deepEqual(Array.from(args), ['messages', '--limit', '5000', '--offset', '0', '--report-shards', '--from', '100', '--to', '109']);
        assert.equal(secrets.talker, talker);
        return pythonResult;
    };
    chatService.connect = async () => connection;
    chatService.ntCore = ntCore;
    chatService.getMessagesInRange = unexpected;
    chatService.getMessagesDetailed = unexpected;
    chatService.listSessions = unexpected;
    chatService.listContacts = unexpected;

    async function query() {
        logs.length = 0;
        warnings.length = 0;
        programProcess.exitCode = 0;
        const program = new Command().exitOverride();
        registerMessagesCommands(program);
        await program.parseAsync(['messages', talker, '-s', '100', '-e', '109', '-n', '5000', '--json', '--non-interactive'], { from: 'user' });
        assert.equal(logs.length, 1);
        return { response: JSON.parse(logs[0]), code: programProcess.exitCode, diagnostic: warnings[0] };
    }

    for (const messages of [[], [one], [one, two]]) {
        pythonResult = { messages, shards: report };
        const result = await query();
        assert.equal(result.code, 0);
        assert.deepEqual(result.response, { success: true, talker, messages });
    }
    for (const [payload, diagnostic] of [
        [{ error: 'WEFLOW_NT_DATABASE_OPEN_FAILED', messages: [] }, 'WEFLOW_NT_DATABASE_OPEN_FAILED'],
        [{ messages: [], shards: { ...report, opened: 1, failed: 1, items: [{ opened: true, reason: null }, { opened: false, reason: 'OPEN_FAILED' }] } }, 'WEFLOW_NT_COVERAGE_INCOMPLETE'],
        [{ messages: [one], shards: { ...report, items: [{ opened: true, reason: null }, { opened: true, reason: 'WINDOW_UNAVAILABLE' }] } }, 'WEFLOW_NT_COVERAGE_INCOMPLETE'],
        [{ messages: [], shards: null }, 'WEFLOW_NT_COVERAGE_INCOMPLETE'],
        [{ messages: null, shards: report }, 'WEFLOW_NT_RESPONSE_INVALID'],
    ]) {
        pythonResult = payload;
        const result = await query();
        assert.equal(result.code, 1);
        assert.equal(result.response.success, false);
        assert.equal(result.diagnostic, 'WEFLOW_NT_DIAGNOSTIC ' + diagnostic);
    }
    connection = { success: false, error: 'WEFLOW_NT_DATABASE_STAT_EACCES' };
    const failed = await query();
    assert.equal(failed.code, 1);
    assert.equal(failed.response.success, false);
    assert.equal(failed.diagnostic, 'WEFLOW_NT_DIAGNOSTIC WEFLOW_NT_DATABASE_STAT_EACCES');
    assert.equal(pythonCalls, 8);
    console.log(JSON.stringify({ status: 'OK', strict_window_cases: 9 }));
}

main().catch(error => {
    console.error(error);
    process.exitCode = 1;
});
