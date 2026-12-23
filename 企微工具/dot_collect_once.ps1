param(
    [ValidatePattern('^\d{4}-\d{2}-\d{2}$')]
    [string] $Date
)

$ErrorActionPreference = 'Stop'
$archive = Join-Path $PSScriptRoot 'wecom-archive/0.0.18'
$tokenPath = Join-Path $archive 'serverData/access-token.dpapi'
$origin = 'http://127.0.0.1:9812'
$python = (Get-Command python.exe -ErrorAction Stop).Source
$argsDaily = @('-I', '-B', (Join-Path $PSScriptRoot 'dot_daily.py'))
if ($Date) { $argsDaily += @('--date', $Date) }

Add-Type -AssemblyName System.Security
Add-Type -AssemblyName System.Net.Http
$handler = [Net.Http.HttpClientHandler]::new()
$handler.AllowAutoRedirect = $false
$handler.UseProxy = $false
$client = [Net.Http.HttpClient]::new($handler)
$client.Timeout = [TimeSpan]::FromSeconds(5)

function Get-ArchiveHealth {
    try {
        $response = $client.GetAsync("$origin/api/v1/health").GetAwaiter().GetResult()
        try {
            if ($response.IsSuccessStatusCode) {
                return $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
            }
        } finally { $response.Dispose() }
    } catch { return $null }
}

try {
    $health = Get-ArchiveHealth
    if (-not $health) {
        Start-Process -FilePath (Join-Path $archive 'WeComArchive.exe') -WorkingDirectory $archive -WindowStyle Hidden
        for ($attempt = 0; $attempt -lt 25 -and -not $health; $attempt++) {
            Start-Sleep -Seconds 1
            $health = Get-ArchiveHealth
        }
    }
    if ($health.status -ne 'ok' -or $health.schema -ne 'server-api.v1' -or $health.version -ne '0.0.18') {
        throw 'WeComArchive 本机采集服务不可用，请检查应用及企微登录状态。'
    }

    $raw = [Security.Cryptography.ProtectedData]::Unprotect(
        [IO.File]::ReadAllBytes($tokenPath), $null,
        [Security.Cryptography.DataProtectionScope]::CurrentUser
    )
    try {
        $client.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new(
            'Bearer', [Text.Encoding]::UTF8.GetString($raw)
        )
    } finally { [Array]::Clear($raw, 0, $raw.Length) }

    $id = [guid]::NewGuid().ToString()
    $request = [Net.Http.HttpRequestMessage]::new('POST',
        "$origin/api/v1/collections/local?include_media=false&data_redaction=true")
    $request.Headers.Add('X-Archive-Task-Id', $id)
    try {
        try {
            $response = $client.SendAsync($request).GetAwaiter().GetResult()
            try {
                $code = [int]$response.StatusCode
                if ($code -in 400,401,403,404,422) { throw "采集请求被拒绝（HTTP $code）。" }
                if ($code -eq 409) {
                    $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                    if ($body -match 'LOCAL_COLLECTION_RUNNING') { throw '已有本机采集正在运行。' }
                }
            } finally { $response.Dispose() }
        } catch [System.OperationCanceledException] {
            # Submission may have reached the service. Observe the same task below.
        } catch [System.Net.Http.HttpRequestException] {
            # Do not send a second POST when the first request's result is uncertain.
        }
    } finally { $request.Dispose() }

    $deadline = [Diagnostics.Stopwatch]::StartNew()
    do {
        $result = $null
        try {
            $result = $client.GetStringAsync("$origin/api/v1/tasks/$id").GetAwaiter().GetResult() |
                ConvertFrom-Json
        } catch [System.Net.Http.HttpRequestException] {
        } catch [System.OperationCanceledException] {}
        if ($result.taskId -eq $id -and $result.kind -eq 'collection') {
            if ($result.status -eq 'completed') {
                & $python @argsDaily
                if ($LASTEXITCODE -ne 0) { throw '采集成功，但日报文件生成失败。' }
                exit 0
            }
            if ($result.status -in 'failed','unknown') {
                throw "本次采集状态为 $($result.status)。任务 ID $id；请查工作台任务中心。"
            }
        }
        Start-Sleep -Seconds 2
    } while ($deadline.Elapsed.TotalSeconds -lt 150)
    throw "本次采集结果尚未确认。任务 ID $id；请查工作台任务中心。"
} finally {
    $client.Dispose()
}
