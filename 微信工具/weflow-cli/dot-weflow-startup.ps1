[CmdletBinding()]
param(
    [switch]$Acceptance,
    [switch]$Receipt,
    [switch]$SyscallCode,
    [switch]$DotOutput,
    [switch]$DeferredOutputBuild,
    [switch]$TraceStartup,
    [switch]$RequireNt,
    [switch]$NoWalScratch
)

$node = 'C:\Program Files\nodejs\node.exe'
$entry = if ($DeferredOutputBuild) { 'builds\deferred-output\cli.cjs' } else { 'node_modules\weflow-cli\cli.cjs' }
$cli = Join-Path $PSScriptRoot $entry
$trace = Join-Path $PSScriptRoot 'dot-weflow-startup-trace.cjs'
$talker = 'wxid_configure_me'
$env:Path = (Join-Path $PSScriptRoot '.weflow-cli\venv\Scripts') + [IO.Path]::PathSeparator + $env:Path
$PSNativeCommandUseErrorActionPreference = $false
if ($RequireNt) {
    if (-not $DeferredOutputBuild) { throw 'RequireNt requires DeferredOutputBuild.' }
    $env:NODE_OPTIONS = $null
    $env:NODE_PATH = $null
    $env:WEFLOW_DOT_NT_ONLY = '1'
    $env:WEFLOW_CACHE_ENABLED = '0'
    $env:WEFLOW_RO_CACHE = 'off'
    $env:PYTHONDONTWRITEBYTECODE = '1'
    if ($Acceptance) { $env:WEFLOW_DOT_COUNT_ONLY = '1' }
}
if ($NoWalScratch) {
    if (-not $RequireNt) { throw 'NoWalScratch requires RequireNt.' }
    $env:WEFLOW_DOT_NO_WAL_SCRATCH = '1'
}
if ($DotOutput) {
    # Normal CLI setting for writable scratch output. Use a dedicated subfolder of
    # the running task's own temporary directory, independent of user data.
    $env:WEFLOW_OUTPUT_DIR = Join-Path ([IO.Path]::GetTempPath()) 'dot-weflow-cli-output'
}

function Get-CheckedAt {
    [DateTimeOffset]::UtcNow.ToOffset([TimeSpan]::FromHours(8)).ToString('o')
}

function Invoke-WeFlowStep {
    param(
        [string]$Step,
        [string[]]$Arguments,
        [switch]$CountMessages
    )
    $report = [ordered]@{
        step = $Step
        exit_code = $null
        code = $null
        syscall = $null
        checked_at = Get-CheckedAt
    }
    try {
        $output = @(& $node @Arguments 2>&1)
        $report.exit_code = $global:LASTEXITCODE
    } catch {
        $ex = $_.Exception
        while ($ex -and $ex -isnot [ComponentModel.Win32Exception]) {
            $ex = $ex.InnerException
        }
        $report.code = if ($ex -and $ex.NativeErrorCode -eq 5) { 'ACCESS_DENIED' } else { 'START_FAILED' }
        $report.syscall = 'CreateProcess'
        return [pscustomobject]$report
    }

    $text = $output -join "`n"
    $stdout = ($output | Where-Object { $_ -is [string] }) -join "`n"
    if ($Step -eq 'cli_version_hook') {
        $report.process_started = $text.Contains('WEFLOW_STARTUP_TRACE_READY')
    }
    if ($report.exit_code -ne 0) {
        if ($text -match '(?m)^WEFLOW_STARTUP_TRACE_ERROR ([A-Z0-9_]+) ([A-Za-z0-9_]+) ([A-Z_]+)') {
            $report.code = $Matches[1]
            $report.syscall = $Matches[2]
            $report.resource_kind = $Matches[3]
        } else {
            if ($text -match "\b(EPERM|EACCES|ENOENT|ENOTDIR|ERR_[A-Z0-9_]+|READ_FAILED)\b") {
                $report.code = $Matches[1]
            }
            if ($text -match "syscall\s*:\s*['`"]([a-zA-Z0-9_]+)['`"]" -or
                $text -match '(?:not permitted|permission denied),\s*([a-zA-Z0-9_]+)') {
                $report.syscall = $Matches[1]
            }
        }
        if ($CountMessages) {
            try {
                $failureLine = $stdout -split '\r?\n' | Where-Object {
                    $_ -match '^\{"success":false,"code":"READ_FAILED",.*\}$'
                } | Select-Object -Last 1
                $failure = ConvertFrom-Json -InputObject $(if ($failureLine) { $failureLine } else { $stdout }) -ErrorAction Stop
                $reason = $failure.failure.code
                if ($reason -in 'connect-failed', 'query-failed', 'schema-mismatch', 'unknown') {
                    $report.failure_kind = $reason
                }
                if ($reason -eq 'connect-failed' -and $failure.failure.detail -match '4\.x\s*\u914d\u7f6e\u4e0d\u5b8c\u6574') {
                    $report.failure_kind = 'config-incomplete'
                    $report.resource_kind = 'USER_CONFIG'
                } elseif ($failure.failure.detail -eq 'WEFLOW_NT_READ_REQUIRED') {
                    $report.failure_kind = 'nt-required'
                    $report.resource_kind = 'NT_DATABASE'
                } elseif ($failure.failure.detail -eq 'WEFLOW_NT_WAL_REQUIRES_SCRATCH') {
                    $report.code = 'WAL_REQUIRES_SCRATCH'
                    $report.resource_kind = 'NT_WAL_SCRATCH'
                } elseif ($failure.failure.detail -match '^WEFLOW_NT_PYTHON_SPAWN_(EPERM|EACCES|ENOENT|UNKNOWN)$') {
                    $report.code = $Matches[1]
                    $report.syscall = 'spawn'
                    $report.resource_kind = 'PYTHON_RUNTIME'
                } elseif ($failure.error -match '\u672a\u5b8c\u6210\u521d\u59cb\u5316') {
                    $report.failure_kind = 'not-initialized'
                    $report.resource_kind = 'USER_CONFIG'
                }
            } catch {
                # Text failures are already summarized above.
            }
            switch -Regex ($text) {
                'WEFLOW_NT_DIAGNOSTIC WEFLOW_NT_WAL_REQUIRES_SCRATCH\b' {
                    $report.code = 'WAL_REQUIRES_SCRATCH'
                    $report.failure_kind = 'query-failed'
                    $report.resource_kind = 'NT_WAL_SCRATCH'
                }
                'WEFLOW_NT_DIAGNOSTIC WEFLOW_NT_DATABASE_STAT_(EACCES|EPERM|ENOENT|ENOTDIR)\b' {
                    $report.code = $Matches[1]
                    $report.syscall = 'stat'
                    $report.failure_kind = 'connect-failed'
                    $report.resource_kind = 'NT_DATABASE'
                }
                'WEFLOW_NT_DIAGNOSTIC WEFLOW_NT_PYTHON_SPAWN_(EPERM|EACCES|ENOENT|UNKNOWN)\b' {
                    $report.code = $Matches[1]
                    $report.syscall = 'spawn'
                    $report.failure_kind = 'query-failed'
                    $report.resource_kind = 'PYTHON_RUNTIME'
                }
                'WEFLOW_NT_DIAGNOSTIC (WEFLOW_NT_READ_REQUIRED|NT_CONNECT_FAILED)\b' {
                    $report.failure_kind = 'connect-failed'
                    $report.resource_kind = 'NT_DATABASE'
                }
                'WEFLOW_NT_DIAGNOSTIC (WEFLOW_NT_DATABASE_OPEN_FAILED|NT_QUERY_FAILED)\b' {
                    $report.failure_kind = 'query-failed'
                    $report.resource_kind = 'NT_DATABASE'
                    if ($Matches[1] -eq 'WEFLOW_NT_DATABASE_OPEN_FAILED') {
                        $report.code = 'NT_DATABASE_OPEN_FAILED'
                    }
                }
            }
        }
        if (-not $report.code) { $report.code = 'CLI_EXIT_UNCLASSIFIED' }
    } elseif ($CountMessages) {
        $report.message_count = $null
        if ($RequireNt) {
            if ($text -match '(?m)^WEFLOW_NT_MESSAGE_COUNT ([0-5])\s*$') {
                $report.message_count = [int]$Matches[1]
            } else {
                $report.code = 'INVALID_RESULT'
                $report.resource_kind = 'CLI_COUNT'
            }
        } else {
            try {
                $payload = ConvertFrom-Json -InputObject $stdout -ErrorAction Stop
                if ($payload.success -ne $true -or $payload.talker -ne $talker -or $null -eq $payload.messages) {
                    throw 'Unexpected CLI response'
                }
                $report.message_count = @($payload.messages).Count
            } catch {
                $report.code = 'INVALID_RESULT'
                $report.resource_kind = 'CLI_JSON'
            }
        }
    } elseif ($text -match '(?m)^v?(\d+\.\d+\.\d+)\s*$') {
        $report.version = $Matches[1]
    } else {
        $report.code = 'NO_VERSION'
    }
    return [pscustomobject]$report
}

$versionArguments = @($cli, '--version')
if ($TraceStartup) {
    $versionArguments = @('--require', $trace) + $versionArguments
}

if ($Acceptance) {
    $version = Invoke-WeFlowStep -Step 'cli_version' -Arguments $versionArguments
    $results = @($version)
    if ($version.exit_code -eq 0 -and $version.version) {
        foreach ($attempt in 1, 2) {
            $messageArguments = @(
                $cli, 'messages', $talker, '-n', '5', '--json', '--non-interactive'
            )
            if ($TraceStartup) { $messageArguments = @('--require', $trace) + $messageArguments }
            $run = Invoke-WeFlowStep -Step "messages_$attempt" -CountMessages -Arguments $messageArguments
            $results += [pscustomobject]@{
                step = $run.step
                exit_code = $run.exit_code
                message_count = $run.message_count
                checked_at = $run.checked_at
            }
            if ($DeferredOutputBuild -and ($run.exit_code -ne 0 -or $run.message_count -ne 5)) {
                $results += [pscustomobject]@{
                    step = "$($run.step)_failure"
                    code = $run.code
                    syscall = $run.syscall
                    failure_kind = $run.failure_kind
                    resource_kind = $run.resource_kind
                }
            }
        }
    }
} else {
    $runtime = Invoke-WeFlowStep -Step 'node_version' -Arguments @('--version')
    $entry = [ordered]@{
        step = 'cli_file_read'
        exit_code = 0
        code = $null
        syscall = 'read'
        checked_at = Get-CheckedAt
    }
    try {
        $stream = [IO.File]::OpenRead($cli)
        try {
            if ($stream.ReadByte() -lt 0) { throw [IO.EndOfStreamException]::new() }
        } finally {
            $stream.Dispose()
        }
    } catch {
        $entry.exit_code = 1
        $entry.code = $_.Exception.GetBaseException().GetType().Name
    }
    $results = @($runtime, [pscustomobject]$entry)
    if ($runtime.exit_code -eq 0 -and $entry.exit_code -eq 0) {
        $direct = Invoke-WeFlowStep -Step 'cli_version' -Arguments $versionArguments
        $results += $direct
        if (-not $TraceStartup -and ($direct.exit_code -ne 0 -or $direct.code)) {
            $results += Invoke-WeFlowStep -Step 'cli_version_hook' -Arguments @('--require', $trace, $cli, '--version')
        }
    }
}
$json = ConvertTo-Json -InputObject $results -Depth 3 -Compress
if ($SyscallCode -and -not $Acceptance) {
    $syscallCodes = @{
        uv_os_homedir = 81
        uv_os_get_passwd = 82
        uv_cwd = 83
        open = 84
        stat = 85
        lstat = 86
        realpath = 87
        readlink = 88
        mkdir = 89
        spawn = 90
        spawnSync = 90
        uv_spawn = 90
        dlopen = 91
        CreateProcess = 92
        read = 93
        access = 94
        getcwd = 83
    }
    $syscall = @($results | Where-Object {
        $_.step -in 'cli_version', 'cli_version_hook' -and $_.exit_code -ne 0 -and
            $_.syscall -and $_.syscall -ne 'UNKNOWN'
    } | Select-Object -First 1 -ExpandProperty syscall)
    $outcome = if ($direct.version) { 0 }
        elseif ($syscall.Count -eq 0) { 95 }
        elseif ($syscallCodes.ContainsKey($syscall[0])) { $syscallCodes[$syscall[0]] }
        else { 96 }
    Write-Output $outcome
    exit $outcome
}
if ($Receipt -and -not $Acceptance) {
    $receiptPath = Join-Path $PSScriptRoot '..\..\.local\dot-weflow-startup-receipt.json'
    Set-Content -LiteralPath $receiptPath -Value $json -Encoding UTF8 -ErrorAction Stop
}
$json
