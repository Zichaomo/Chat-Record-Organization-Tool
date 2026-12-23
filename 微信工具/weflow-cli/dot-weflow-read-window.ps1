[CmdletBinding(DefaultParameterSetName = 'Read')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Read')][string]$Talker,
    [Parameter(Mandatory, ParameterSetName = 'Contact')][string]$ContactName,
    [Parameter(Mandatory, ParameterSetName = 'Read')]
    [Parameter(Mandatory, ParameterSetName = 'Contact')][long]$StartUnix,
    [Parameter(Mandatory, ParameterSetName = 'Read')]
    [Parameter(Mandatory, ParameterSetName = 'Contact')][long]$EndUnix,
    [Parameter(Mandatory, ParameterSetName = 'Test')][switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$nodePath = 'C:\Program Files\nodejs\node.exe'
$cliPath = Join-Path $PSScriptRoot 'builds/deferred-output/cli.cjs'
$failureLabels = @{
    WEFLOW_NT_COVERAGE_INCOMPLETE = 'NT_COVERAGE_INCOMPLETE'
    WEFLOW_NT_RESPONSE_INVALID = 'NT_RESPONSE_INVALID'
    WAL_REQUIRES_SCRATCH = 'WAL_REQUIRES_SCRATCH'
    WEFLOW_NT_WAL_REQUIRES_SCRATCH = 'WAL_REQUIRES_SCRATCH'
    WEFLOW_NT_DATABASE_OPEN_FAILED = 'NT_DATABASE_OPEN_FAILED'
    WEFLOW_NT_DATABASE_STAT_EACCES = 'NT_DATABASE_STAT_EACCES'
    WEFLOW_NT_DATABASE_STAT_EPERM = 'NT_DATABASE_STAT_EPERM'
    WEFLOW_NT_DATABASE_STAT_ENOENT = 'NT_DATABASE_STAT_ENOENT'
    WEFLOW_NT_DATABASE_STAT_ENOTDIR = 'NT_DATABASE_STAT_ENOTDIR'
    WEFLOW_NT_PYTHON_SPAWN_EPERM = 'NT_PYTHON_SPAWN_EPERM'
    WEFLOW_NT_PYTHON_SPAWN_EACCES = 'NT_PYTHON_SPAWN_EACCES'
    WEFLOW_NT_PYTHON_SPAWN_ENOENT = 'NT_PYTHON_SPAWN_ENOENT'
    WEFLOW_NT_PYTHON_SPAWN_UNKNOWN = 'NT_PYTHON_SPAWN_UNKNOWN'
    NT_QUERY_FAILED = 'NT_QUERY_FAILED'
    NT_CONNECT_FAILED = 'NT_CONNECT_FAILED'
    READ_FAILED = 'READ_FAILED'
    CONNECT_FAILED = 'CONNECT_FAILED'
    CONFIG_INCOMPLETE = 'CONFIG_INCOMPLETE'
}

function Invoke-WindowProcess([string]$Executable, [string[]]$Arguments) {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Executable
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    $outBytes = [IO.MemoryStream]::new()
    $errBytes = [IO.MemoryStream]::new()
    $exitCode = $null
    try {
        try {
            if (!$process.Start()) { throw 'Process did not start' }
        } catch {
            return @{ status = 'READ_START_FAILED'; exitCode = $null }
        }
        try {
            $outTask = $process.StandardOutput.BaseStream.CopyToAsync($outBytes)
            $errTask = $process.StandardError.BaseStream.CopyToAsync($errBytes)
            $process.WaitForExit()
            $exitCode = $process.ExitCode
            [void]$outTask.GetAwaiter().GetResult()
            [void]$errTask.GetAwaiter().GetResult()
        } catch {
            return @{ status = 'READ_CAPTURE_FAILED'; exitCode = $exitCode }
        }
        try {
            $utf8 = [Text.UTF8Encoding]::new($false, $true)
            return @{
                status = 'CAPTURED'
                exitCode = $exitCode
                stdout = $utf8.GetString($outBytes.ToArray())
                stderr = $utf8.GetString($errBytes.ToArray())
            }
        } catch {
            return @{ status = 'READ_ENCODING_INVALID'; exitCode = $exitCode }
        }
    } finally {
        $outBytes.Dispose()
        $errBytes.Dispose()
        $process.Dispose()
    }
}

function Resolve-WindowContact([string]$Name) {
    $resolver = @'
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
const build = process.argv[1];
const name = process.argv[2];
try {
    const { configService } = await import(pathToFileURL(resolve(build, 'dist/src/services/configService.js')));
    const { NtCore } = await import(pathToFileURL(resolve(build, 'dist/src/core/ntCore.js')));
    const core = new NtCore(configService.get('ntDbPath') || '', configService.get('ntKey') || '', configService.get('ntSalt') || '');
    core.contactDbPath = configService.get('contactDbPath');
    core.contactKey = configService.get('contactKey');
    core.contactSalt = configService.get('contactSalt');
    const result = await core.callPython(['resolve-exact-private-contact'], { keyword: name });
    console.log(JSON.stringify({ status: result.status, talker: result.talker }));
} catch {
    console.log(JSON.stringify({ status: 'CONTACT_RESOLVER_FAILED' }));
    process.exitCode = 1;
}
'@
    $capture = Invoke-WindowProcess $nodePath @('--input-type=module', '-e', $resolver, (Split-Path -Parent $cliPath), $Name)
    if ($capture.status -ne 'CAPTURED') {
        return @{ status = 'CONTACT_PROCESS_FAILED'; exitCode = $capture.exitCode }
    }
    try {
        $result = ConvertFrom-Json -InputObject $capture.stdout -AsHashtable -NoEnumerate
        if ($result -is [Collections.IDictionary] -and $result['status'] -ceq 'OK' -and $capture.exitCode -eq 0 -and
            $result['talker'] -is [string] -and $result['talker'] -cmatch '^wxid_[A-Za-z0-9_-]{1,100}$') {
            return @{ status = 'OK'; talker = $result['talker']; exitCode = $capture.exitCode }
        }
        if ($result -is [Collections.IDictionary] -and $result['status'] -cin @(
            'CONTACT_DATABASE_UNAVAILABLE', 'CONTACT_INPUT_INVALID', 'CONTACT_NOT_FOUND',
            'CONTACT_NOT_UNIQUE', 'CONTACT_PERMISSION_DENIED', 'CONTACT_READ_FAILED',
            'CONTACT_RESOLVER_FAILED', 'WAL_REQUIRES_SCRATCH'
        )) {
            return @{ status = $result['status']; exitCode = $capture.exitCode }
        }
    } catch {
        return @{ status = 'CONTACT_RESPONSE_INVALID'; exitCode = $capture.exitCode }
    }
    return @{ status = 'CONTACT_RESPONSE_INVALID'; exitCode = $capture.exitCode }
}

function ConvertFrom-WindowResponse($Capture, [string]$Target, [long]$From, [long]$To) {
    $result = @{ status = $Capture.status; exitCode = $Capture.exitCode; messages = $null }
    if ($Capture.status -ne 'CAPTURED') { return $result }

    $output = $Capture.stdout.Trim().TrimStart([char]0xFEFF).Trim()
    $failureMarker = $null
    foreach ($line in ($Capture.stderr -split '\r?\n')) {
        if ($line -cmatch '^WEFLOW_NT_DIAGNOSTIC ([A-Z_]+)$') {
            $label = $Matches[1]
            if ($failureLabels.ContainsKey($label)) { $failureMarker = $failureLabels[$label] }
        }
    }
    $output = $output -creplace '\AWEFLOW_STARTUP_TRACE_READY(?:\r?\n|\z)', ''
    try {
        $document = [Text.Json.JsonDocument]::Parse($output)
        $document.Dispose()
        $value = ConvertFrom-Json -InputObject $output -AsHashtable -NoEnumerate
    } catch {
        $result.status = if ($failureMarker) { $failureMarker } elseif ($Capture.exitCode -ne 0) { 'READ_PROCESS_FAILED' } else { 'READ_JSON_INVALID' }
        return $result
    }
    if ($value -is [Collections.IDictionary] -and $value['success'] -is [bool] -and !$value['success']) {
        $label = if ($value['code'] -is [string] -and $failureLabels.ContainsKey($value['code'])) { $failureLabels[$value['code']] } else { 'READ_CLI_ERROR' }
        $result.status = if ($failureMarker) { $failureMarker } else { $label }
        return $result
    }
    if ($failureMarker -or $Capture.exitCode -ne 0) {
        $result.status = if ($failureMarker) { $failureMarker } else { 'READ_PROCESS_FAILED' }
        return $result
    }
    if ($value -isnot [Collections.IDictionary] -or $value['success'] -isnot [bool] -or
        !$value['success'] -or $value['talker'] -isnot [string] -or $value['talker'] -cne $Target -or
        $value['messages'] -isnot [array]) {
        $result.status = 'READ_RESPONSE_INVALID'
        return $result
    }
    $timestamps = [Collections.Generic.List[long]]::new()
    foreach ($message in $value['messages']) {
        if ($message -isnot [Collections.IDictionary] -or
            ($message['createTime'] -isnot [long] -and $message['createTime'] -isnot [int]) -or
            $message['createTime'] -lt $From -or $message['createTime'] -gt $To) {
            $result.status = 'READ_MESSAGE_INVALID'
            return $result
        }
        $timestamps.Add([long]$message['createTime'])
    }
    $result.status = 'OK'
    $result.messages = $value['messages']
    $result.timestamps = $timestamps
    return $result
}

function Format-Beijing([DateTimeOffset]$Time) {
    $Time.ToOffset([TimeSpan]::FromHours(8)).ToString('yyyy-MM-dd HH:mm:ss zzz')
}

function Get-WindowTaskSignals([array]$Messages) {
    $signals = [ordered]@{
        文件交付 = @{}; 会议安排 = @{}; 付款报销 = @{}; 材料审核 = @{}; 进度跟进 = @{}
    }
    $topics = [ordered]@{
        文件交付 = '提交|交付|发给|发过来|上传'
        会议安排 = '会议|会面|开会|预约'
        付款报销 = '付款|打款|报销'
        材料审核 = '审核|审批|签字|签署'
        进度跟进 = '跟进|回复|反馈|确认'
    }
    foreach ($message in $Messages) {
        $body = if ($message['parsedContent'] -is [string]) { $message['parsedContent'] } else { '' }
        if ($body -notmatch '请|需要|务必|麻烦|截止|待办|尽快|记得|之前|前完成') { continue }
        if ($body -match '不用|取消|无需|已提交|已完成|已经完成|已取消|已付款|已确认|已经处理') { continue }
        $dates = [Collections.Generic.List[string]]::new()
        foreach ($match in [regex]::Matches($body, '(?:截止(?:到|于)?|最晚(?:在|到)?|不晚于)\s*(?<ymd>20[0-9]{2}-[0-9]{2}-[0-9]{2}|20[0-9]{2}年[0-9]{1,2}月[0-9]{1,2}日)')) {
            $date = [datetime]::MinValue
            if ([datetime]::TryParseExact($match.Groups['ymd'].Value, [string[]]@('yyyy-MM-dd','yyyy年M月d日'), [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$date)) {
                $dates.Add($date.ToString('yyyy-MM-dd'))
            }
        }
        foreach ($topic in $topics.Keys) {
            if ($body -notmatch $topics[$topic]) { continue }
            if ($dates.Count -eq 0) { $signals[$topic]['待确认'] = $true }
            foreach ($date in $dates) { $signals[$topic][$date] = $true }
        }
    }
    foreach ($topic in $topics.Keys) {
        if ($signals[$topic].Count -gt 0) {
            [ordered]@{ category = $topic; possible_deadlines = @($signals[$topic].Keys | Sort-Object) }
        }
    }
}

function Get-WindowReport($Read, [long]$From, [long]$To) {
    $report = [ordered]@{
        status = $Read.status
        cli_exit_code = $Read.exitCode
        checked_at = Format-Beijing ([DateTimeOffset]::UtcNow)
        from = Format-Beijing ([DateTimeOffset]::FromUnixTimeSeconds($From))
        to = Format-Beijing ([DateTimeOffset]::FromUnixTimeSeconds($To))
        count = $null
        hit_limit = $null
        earliest = $null
        latest = $null
        task_signals = @()
    }
    if ($Read.status -ne 'OK') { return $report }
    $report.count = $Read.messages.Count
    $report.hit_limit = $report.count -ge 5000
    if ($report.count -gt 0) {
        $minimum = [long]::MaxValue
        $maximum = [long]::MinValue
        foreach ($instant in $Read.timestamps) {
            $minimum = [Math]::Min($minimum, $instant)
            $maximum = [Math]::Max($maximum, $instant)
        }
        $report.earliest = Format-Beijing ([DateTimeOffset]::FromUnixTimeSeconds($minimum))
        $report.latest = Format-Beijing ([DateTimeOffset]::FromUnixTimeSeconds($maximum))
    }
    try {
        $report.task_signals = @(Get-WindowTaskSignals $Read.messages)
    } catch {
        $report.status = 'CANDIDATE_SUMMARY_FAILED'
    }
    return $report
}

if ($SelfTest) {
    $one = @{ createTime = 101; parsedContent = '请提交中文文件，截止2026-12-17；引号"与换行' + [char]10 }
    $many = @($one, @{ createTime = 103; parsedContent = '测试' })
    $first = @{ success = $true; talker = 'wxid_fixture'; messages = @() }
    $second = @{ success = $true; talker = 'wxid_fixture'; messages = @($one) }
    $third = @{ success = $true; talker = 'wxid_fixture'; messages = $many }
    $testCases = @(
        @{ name = 'empty'; json = $first; exitCode = 0; expected = 'OK'; count = 0 }
        @{ name = 'single_utf8_stderr'; json = $second; stderr = '合成诊断'; exitCode = 0; expected = 'OK'; count = 1 }
        @{ name = 'multiple_bom_banner'; json = $third; prefix = [string][char]0xfeff + 'WEFLOW_STARTUP_TRACE_READY' + [char]10; exitCode = 0; expected = 'OK'; count = 2 }
        @{ name = 'unknown_stdout'; json = $second; prefix = 'unknown' + [char]10; exitCode = 0; expected = 'READ_JSON_INVALID' }
        @{ name = 'nonzero_with_success_json'; json = $second; exitCode = 7; expected = 'READ_PROCESS_FAILED' }
        @{ name = 'structured_failure'; json = @{ success = $false; code = 'READ_FAILED' }; stderr = 'WEFLOW_NT_DIAGNOSTIC WEFLOW_NT_COVERAGE_INCOMPLETE'; exitCode = 1; expected = 'NT_COVERAGE_INCOMPLETE' }
        @{ name = 'structured_failure_exit_zero'; json = @{ success = $false; code = 'READ_FAILED' }; exitCode = 0; expected = 'READ_FAILED' }
        @{ name = 'array_required'; json = @{ success = $true; talker = 'wxid_fixture'; messages = $one }; exitCode = 0; expected = 'READ_RESPONSE_INVALID' }
        @{ name = 'talker_required'; json = @{ success = $true; talker = 'wxid_other_fixture'; messages = @() }; exitCode = 0; expected = 'READ_RESPONSE_INVALID' }
        @{ name = 'window_required'; json = @{ success = $true; talker = 'wxid_fixture'; messages = @(@{ createTime = 99 }) }; exitCode = 0; expected = 'READ_MESSAGE_INVALID' }
        @{ name = 'invalid_utf8'; json = $first; exitCode = 0; badBytes = $true; expected = 'READ_ENCODING_INVALID' }
        @{ name = 'extra_json'; json = $first; suffix = '{}'; exitCode = 0; expected = 'READ_JSON_INVALID' }
    )
    $testSource = "const a = process.argv.slice(1); if (a[3] === 'True') process.stdout.write(Buffer.from([0xc3,0x28])); else process.stdout.write(Buffer.from(a[0], 'base64')); process.stderr.write(Buffer.from(a[1], 'base64')); process.exitCode = Number(a[2]);"
    $casesPassed = 0
    foreach ($case in $testCases) {
        $testOutput = [string]$case['prefix'] + (ConvertTo-Json -InputObject $case.json -Depth 6) + [string]$case['suffix']
        $outArg = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($testOutput))
        $errArg = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$case['stderr']))
        $capture = Invoke-WindowProcess $nodePath @('-e', $testSource, $outArg, $errArg, [string]$case.exitCode, [string]([bool]$case['badBytes']))
        $read = ConvertFrom-WindowResponse $capture 'wxid_fixture' 100 104
        if ($read.status -ne $case.expected -or $read.exitCode -ne $case.exitCode) {
            throw ('Synthetic result mismatch: ' + $case.name + ' / ' + $read.status)
        }
        if ($read.status -eq 'OK') {
            $report = Get-WindowReport $read 100 104
            if ($report.count -ne $case['count'] -or $report.status -ne 'OK') { throw ('Synthetic count mismatch: ' + $case.name) }
            if ($case['count'] -gt 0 -and ($read.messages[0].parsedContent -cne $one.parsedContent -or
                $report.task_signals.Count -ne 1 -or $report.task_signals[0].possible_deadlines[0] -ne '2026-12-17')) {
                throw ('Synthetic UTF-8 or candidate mismatch: ' + $case.name)
            }
        }
        $casesPassed += 1
    }
    [ordered]@{ status = 'OK'; synthetic_cases = $casesPassed } | ConvertTo-Json -Compress
    return
}

if (($PSCmdlet.ParameterSetName -eq 'Read' -and $Talker -cnotmatch '^wxid_[A-Za-z0-9_-]{1,100}$') -or
    ($PSCmdlet.ParameterSetName -eq 'Contact' -and [string]::IsNullOrWhiteSpace($ContactName)) -or
    $StartUnix -le 0 -or $EndUnix -le $StartUnix -or $EndUnix -gt 253402300799) {
    [ordered]@{ status = 'READ_INPUT_INVALID'; cli_exit_code = $null; count = $null } | ConvertTo-Json -Compress
    return
}

$processEnv = @{
    WEFLOW_DOT_NT_ONLY = '1'; WEFLOW_CACHE_ENABLED = '0'; WEFLOW_RO_CACHE = 'off'
    WEFLOW_DOT_NO_WAL_SCRATCH = $null
    WEFLOW_DOT_COUNT_ONLY = $null; WEFLOW_ALLOW_PLAINTEXT_CACHE = $null
    WEFLOW_SHARED_CACHE_DIR = $null; WEFLOW_DOT_STARTUP_TRACE = $null
    NODE_OPTIONS = $null; NODE_PATH = $null; PYTHONDONTWRITEBYTECODE = '1'
}
$originalEnv = @{}
try {
    if ([string]::IsNullOrWhiteSpace($env:WEFLOW_TMPDIR)) {
        Get-WindowReport @{ status = 'SCRATCH_NOT_CONFIGURED'; exitCode = $null } $StartUnix $EndUnix | ConvertTo-Json -Compress
        return
    }
    foreach ($name in $processEnv.Keys) {
        $originalEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $processEnv[$name], 'Process')
    }
    if ($PSCmdlet.ParameterSetName -eq 'Contact') {
        $match = Resolve-WindowContact $ContactName
        if ($match.status -ne 'OK') {
            $report = Get-WindowReport @{ status = $match.status; exitCode = $null } $StartUnix $EndUnix
            $report['contact_exit_code'] = $match.exitCode
            $report | ConvertTo-Json -Compress
            return
        }
        $Talker = $match.talker
    }
    $capture = Invoke-WindowProcess $nodePath @($cliPath, 'messages', $Talker, '-s', [string]$StartUnix, '-e', [string]$EndUnix, '-n', '5000', '--json', '--non-interactive')
    $read = ConvertFrom-WindowResponse $capture $Talker $StartUnix $EndUnix
    Get-WindowReport $read $StartUnix $EndUnix | ConvertTo-Json -Depth 6 -Compress
} catch {
    [ordered]@{ status = 'READ_WRAPPER_FAILED'; cli_exit_code = $null; count = $null } | ConvertTo-Json -Compress
} finally {
    foreach ($name in $originalEnv.Keys) {
        [Environment]::SetEnvironmentVariable($name, $originalEnv[$name], 'Process')
    }
}
