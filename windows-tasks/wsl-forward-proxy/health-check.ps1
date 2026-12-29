# Local-only health check for the forward proxy.
# Probes 127.0.0.1 only. Never stops a listening process. Never probes the internet.
# Recovery starts a caller-supplied scheduled task only when the port is refused,
# the task is Ready, no matching process exists, and the backoff window allows it.
# ASCII on purpose: Windows PowerShell 5.1 reads BOM-less UTF-8 as ANSI.

param(
    [int]$Port = 27890,
    [string]$TaskName = '',
    [int]$ProbeTimeoutMs = 2000,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
$base = $env:LOCALAPPDATA
if (-not $base) { $base = $env:TEMP }
$StatePath = Join-Path $base 'win-forward-proxy-recover.json'
$StatusPath = Join-Path $base 'win-forward-proxy-health.json'
$MaxAttempts = 3
$WindowSec = 6 * 60 * 60
$BackoffSec = @(120, 600, 1800)

function Write-Status([string]$Status, [string]$Action) {
    @{ ts = (Get-Date).ToUniversalTime().ToString('o'); status = $Status; action = $Action } |
        ConvertTo-Json -Compress | Set-Content -LiteralPath $StatusPath -Encoding ascii
}

function Get-StartDecision {
    param(
        [string]$Probe,
        [string]$TaskState,
        [int]$ProcessCount,
        [int]$Attempts,
        [datetime]$LastAttempt,
        [datetime]$Now,
        [datetime]$WindowStart,
        [bool]$CanStart
    )
    if ($Probe -eq 'alive') { return 'skip' }
    if ($Probe -eq 'wedge') { return 'wake' }
    if ($ProcessCount -gt 0 -or $TaskState -eq 'Running') { return 'wake' }
    if (-not $CanStart -or $TaskState -ne 'Ready') { return 'wake' }
    $inWindow = $WindowStart -gt [datetime]::MinValue -and (($Now - $WindowStart).TotalSeconds -lt $WindowSec)
    $used = $(if ($inWindow) { $Attempts } else { 0 })
    if ($used -ge $MaxAttempts) { return 'exhausted' }
    if ($used -gt 0 -and $LastAttempt -gt [datetime]::MinValue) {
        $wait = $BackoffSec[[Math]::Min($used - 1, $BackoffSec.Length - 1)]
        if (($Now - $LastAttempt).TotalSeconds -lt $wait) { return 'wait' }
    }
    return 'start'
}

function Test-ProxyProbe {
    param([int]$LocalPort, [int]$TimeoutMs)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $wait = $client.BeginConnect('127.0.0.1', $LocalPort, $null, $null)
        if (-not $wait.AsyncWaitHandle.WaitOne($TimeoutMs)) { return 'ambiguous' }
        try { $client.EndConnect($wait) } catch {
            $sock = $_.Exception.InnerException
            if ($sock -and $sock.SocketErrorCode -eq [System.Net.Sockets.SocketError]::ConnectionRefused) { return 'refused' }
            if ($_.Exception.Message -match 'refused') { return 'refused' }
            return 'ambiguous'
        }
        $stream = $client.GetStream()
        $stream.ReadTimeout = $TimeoutMs
        $stream.WriteTimeout = $TimeoutMs
        $payload = [Text.Encoding]::ASCII.GetBytes("GET /health HTTP/1.1`r`nHost: 127.0.0.1`r`nConnection: close`r`n`r`n")
        $stream.Write($payload, 0, $payload.Length)
        $buf = New-Object byte[] 128
        $read = $stream.Read($buf, 0, $buf.Length)
        if ($read -gt 0) { return 'alive' }
        return 'wedge'
    } catch [System.IO.IOException] {
        return 'wedge'
    } catch {
        return 'ambiguous'
    } finally {
        if ($client.Connected) { $client.Close() }
        $client.Dispose()
    }
}

function Get-ForwardProcessCount {
    @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -eq 'node.exe' -and $_.CommandLine -like '*win-forward-proxy.js*'
    }).Count
}

function Read-RecoverState {
    if (-not (Test-Path -LiteralPath $StatePath)) {
        return @{ attempts = 0; lastAttempt = [datetime]::MinValue; windowStart = [datetime]::MinValue }
    }
    try {
        $raw = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
        return @{
            attempts = [int]$raw.attempts
            lastAttempt = $(if ($raw.lastAttempt) { [datetime]$raw.lastAttempt } else { [datetime]::MinValue })
            windowStart = $(if ($raw.windowStart) { [datetime]$raw.windowStart } else { [datetime]::MinValue })
        }
    } catch {
        return @{ attempts = 0; lastAttempt = [datetime]::MinValue; windowStart = [datetime]::MinValue }
    }
}

function Save-RecoverState($state) {
    @{
        attempts = $state.attempts
        lastAttempt = $(if ($state.lastAttempt -gt [datetime]::MinValue) { $state.lastAttempt.ToUniversalTime().ToString('o') } else { $null })
        windowStart = $(if ($state.windowStart -gt [datetime]::MinValue) { $state.windowStart.ToUniversalTime().ToString('o') } else { $null })
    } | ConvertTo-Json -Compress | Set-Content -LiteralPath $StatePath -Encoding ascii
}

if ($SelfTest) {
    $now = Get-Date '2026-01-01T12:00:00'
    $old = $now.AddMinutes(-1)
    $checks = @(
        @{ n = 'alive'; e = 'skip'; d = (Get-StartDecision -Probe alive -TaskState Ready -ProcessCount 0 -Attempts 0 -LastAttempt ([datetime]::MinValue) -Now $now -WindowStart ([datetime]::MinValue) -CanStart $true) },
        @{ n = 'wedge'; e = 'wake'; d = (Get-StartDecision -Probe wedge -TaskState Ready -ProcessCount 1 -Attempts 0 -LastAttempt ([datetime]::MinValue) -Now $now -WindowStart ([datetime]::MinValue) -CanStart $true) },
        @{ n = 'process-up'; e = 'wake'; d = (Get-StartDecision -Probe refused -TaskState Ready -ProcessCount 1 -Attempts 0 -LastAttempt ([datetime]::MinValue) -Now $now -WindowStart ([datetime]::MinValue) -CanStart $true) },
        @{ n = 'task-running'; e = 'wake'; d = (Get-StartDecision -Probe refused -TaskState Running -ProcessCount 0 -Attempts 0 -LastAttempt ([datetime]::MinValue) -Now $now -WindowStart ([datetime]::MinValue) -CanStart $true) },
        @{ n = 'no-task'; e = 'wake'; d = (Get-StartDecision -Probe refused -TaskState missing -ProcessCount 0 -Attempts 0 -LastAttempt ([datetime]::MinValue) -Now $now -WindowStart ([datetime]::MinValue) -CanStart $false) },
        @{ n = 'backoff'; e = 'wait'; d = (Get-StartDecision -Probe refused -TaskState Ready -ProcessCount 0 -Attempts 1 -LastAttempt $old -Now $now -WindowStart $old -CanStart $true) },
        @{ n = 'exhausted'; e = 'exhausted'; d = (Get-StartDecision -Probe refused -TaskState Ready -ProcessCount 0 -Attempts 3 -LastAttempt $now.AddHours(-2) -Now $now -WindowStart $now.AddHours(-2) -CanStart $true) },
        @{ n = 'start'; e = 'start'; d = (Get-StartDecision -Probe refused -TaskState Ready -ProcessCount 0 -Attempts 1 -LastAttempt $now.AddMinutes(-5) -Now $now -WindowStart $now.AddMinutes(-5) -CanStart $true) }
    )
    $bad = @($checks | Where-Object { $_.d -ne $_.e })
    if ($bad.Count -gt 0) {
        $bad | ForEach-Object { Write-Output ("FAIL " + $_.n + " got " + $_.d) }
        exit 1
    }
    Write-Output 'SELFTEST_OK'
    exit 0
}

$canStart = -not [string]::IsNullOrWhiteSpace($TaskName)
$probe = Test-ProxyProbe -LocalPort $Port -TimeoutMs $ProbeTimeoutMs
$taskState = 'missing'
if ($canStart) {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) { $taskState = [string]$task.State }
}
$procCount = Get-ForwardProcessCount
$state = Read-RecoverState
$now = Get-Date
$decision = Get-StartDecision -Probe $probe -TaskState $taskState -ProcessCount $procCount -Attempts $state.attempts -LastAttempt $state.lastAttempt -Now $now -WindowStart $state.windowStart -CanStart $canStart

if ($decision -eq 'start') {
    $inWindow = $state.windowStart -gt [datetime]::MinValue -and (($now - $state.windowStart).TotalSeconds -lt $WindowSec)
    if (-not $inWindow) {
        $state.attempts = 0
        $state.windowStart = $now
    }
    $state.attempts += 1
    $state.lastAttempt = $now
    Save-RecoverState $state
    try {
        Start-ScheduledTask -TaskName $TaskName
    } catch {
        Write-Status 'start-failed' 'none'
        exit 0
    }
    Start-Sleep -Seconds 2
    $again = Test-ProxyProbe -LocalPort $Port -TimeoutMs $ProbeTimeoutMs
    if ($again -eq 'alive') {
        Write-Status 'recovered' 'started'
        exit 2
    }
    Write-Status 'start-failed' 'started'
    exit 0
}

switch ($decision) {
    'skip' { Write-Status 'alive' 'none'; exit 2 }
    'wait' { Write-Status 'backoff' 'none'; exit 2 }
    'exhausted' { Write-Status 'exhausted' 'none'; exit 0 }
    default { Write-Status $(if ($probe -eq 'wedge') { 'wedge' } else { 'ambiguous' }) 'none'; exit 0 }
}
