# Local health check for the loopback forward proxy.
# Compares anonymous direct TLS with proxy CONNECT/TLS. A listening port is not
# treated as healthy. Never stops a process and never starts one that still has
# connections. ASCII on purpose: Windows PowerShell 5.1 reads BOM-less UTF-8 as ANSI.

param(
    [int]$Port = 27890,
    [string]$TaskName = '',
    [string]$BridgeHost = '',
    [int]$BridgePort = 0,
    [string]$WslDistro = '',
    [int]$TimeoutMs = 3000,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
$base = $env:LOCALAPPDATA
if (-not $base) { $base = $env:TEMP }
$StatePath = Join-Path $base 'win-forward-proxy-recover.json'
$StatusPath = Join-Path $base 'win-forward-proxy-health.json'
$HistoryPath = Join-Path $base 'win-forward-proxy-health-history.jsonl'
$MaxAttempts = 3
$WindowSec = 6 * 60 * 60
$BackoffSec = @(120, 600, 1800)
$HistoryCap = 24
$Targets = @('example.com', 'github.com', 'api.openai.com', 'chatgpt.com', 'api.anthropic.com')

function Write-Status([string]$Status, [string]$Action, [string]$Class) {
    @{ ts = (Get-Date).ToUniversalTime().ToString('o'); status = $Status; action = $Action; class = $Class } |
        ConvertTo-Json -Compress | Set-Content -LiteralPath $StatusPath -Encoding ascii
}

function Add-History([string]$Class, [int]$Streak, [bool]$Alert, [int]$DirectOk, [int]$ProxyOk) {
    $line = (@{
        ts = (Get-Date).ToUniversalTime().ToString('o')
        class = $Class
        streak = $Streak
        alert = $Alert
        directOk = $DirectOk
        proxyOk = $ProxyOk
    } | ConvertTo-Json -Compress)
    $prev = @()
    if (Test-Path -LiteralPath $HistoryPath) {
        $prev = @(Get-Content -LiteralPath $HistoryPath -Tail $HistoryCap)
    }
    $prev = @($prev + $line) | Select-Object -Last $HistoryCap
    Set-Content -LiteralPath $HistoryPath -Value $prev -Encoding ascii
}

function Get-LastHistory {
    if (-not (Test-Path -LiteralPath $HistoryPath)) { return $null }
    $line = @(Get-Content -LiteralPath $HistoryPath -Tail 1) | Select-Object -Last 1
    if (-not $line) { return $null }
    try { return $line | ConvertFrom-Json } catch { return $null }
}

function Get-HealthClass {
    param(
        [int]$DirectOk,
        [int]$DirectFail,
        [string]$ProxyTcp,
        [string]$ProxyConnect,
        [string]$BridgeTcp,
        [string]$BridgeConnect,
        [int]$ProxyOk,
        [int]$ProxyFail,
        [int]$SingleBoth
    )
    if ($ProxyTcp -eq 'refused') { return 'proxy-down' }
    if ($ProxyTcp -eq 'ok' -and $ProxyConnect -eq 'timeout') { return 'proxy-wedge' }
    if ($BridgeTcp -and $BridgeTcp -ne 'skip' -and $ProxyConnect -eq 'ok' -and $BridgeConnect -ne 'ok') { return 'bridge' }
    if ($DirectOk -eq 0 -and $DirectFail -gt 0) { return 'external' }
    if ($SingleBoth -eq 1 -and $ProxyFail -eq 1 -and $DirectFail -eq 1) { return 'single-site' }
    if ($ProxyOk -gt 0 -and $ProxyFail -eq 0 -and $DirectFail -eq 0) { return 'healthy' }
    if ($ProxyOk -gt 0 -and $ProxyFail -eq 1 -and $DirectFail -eq 0) { return 'single-site' }
    if ($DirectOk -gt 0 -and $ProxyOk -eq 0) { return 'proxy-wedge' }
    return 'ambiguous'
}

function Get-AlertDecision {
    param([string]$Class, $Previous)
    $bad = @('proxy-wedge', 'proxy-down', 'bridge', 'external', 'single-site', 'ambiguous')
    if ($Class -eq 'healthy') {
        if ($Previous -and $bad -contains [string]$Previous.class) { return @{ class = 'recovered'; streak = 0; alert = $false } }
        return @{ class = 'healthy'; streak = 0; alert = $false }
    }
    $streak = 1
    if ($Previous -and [string]$Previous.class -eq $Class) { $streak = [int]$Previous.streak + 1 }
    return @{ class = $Class; streak = $streak; alert = ($streak -ge 2) }
}

function Get-StartDecision {
    param(
        [string]$Probe,
        [string]$TaskState,
        [int]$ProcessCount,
        [int]$Established,
        [int]$Attempts,
        [datetime]$LastAttempt,
        [datetime]$Now,
        [datetime]$WindowStart,
        [bool]$CanStart
    )
    if ($Established -gt 0) { return 'wake' }
    if ($Probe -ne 'refused') { return 'skip' }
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

function Test-TcpOpen {
    param([string]$HostName, [int]$LocalPort, [int]$WaitMs)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $wait = $client.BeginConnect($HostName, $LocalPort, $null, $null)
        if (-not $wait.AsyncWaitHandle.WaitOne($WaitMs)) { return 'timeout' }
        try { $client.EndConnect($wait) } catch {
            $sock = $_.Exception.InnerException
            if ($sock -and $sock.SocketErrorCode -eq [System.Net.Sockets.SocketError]::ConnectionRefused) { return 'refused' }
            if ($_.Exception.Message -match 'refused') { return 'refused' }
            return 'fail'
        }
        return 'ok'
    } catch {
        return 'fail'
    } finally {
        $client.Dispose()
    }
}

function Test-TlsDirect {
    param([string]$Target, [int]$WaitMs)
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $wait = $tcp.BeginConnect($Target, 443, $null, $null)
        if (-not $wait.AsyncWaitHandle.WaitOne($WaitMs)) { return 'timeout' }
        $tcp.EndConnect($wait)
        $ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false)
        $ssl.ReadTimeout = $WaitMs
        $ssl.AuthenticateAsClient($Target)
        if (-not $ssl.IsAuthenticated) { return 'tls' }
        return 'ok'
    } catch {
        if ($_.Exception.Message -match 'refused') { return 'refused' }
        return 'fail'
    } finally {
        $tcp.Dispose()
    }
}

function Test-ProxyConnect {
    param([string]$ProxyHost, [int]$ProxyPort, [string]$Target, [int]$WaitMs)
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $wait = $tcp.BeginConnect($ProxyHost, $ProxyPort, $null, $null)
        if (-not $wait.AsyncWaitHandle.WaitOne($WaitMs)) { return 'timeout' }
        try { $tcp.EndConnect($wait) } catch {
            if ($_.Exception.InnerException -and $_.Exception.InnerException.SocketErrorCode -eq [System.Net.Sockets.SocketError]::ConnectionRefused) { return 'refused' }
            return 'fail'
        }
        $stream = $tcp.GetStream()
        $stream.ReadTimeout = $WaitMs
        $stream.WriteTimeout = $WaitMs
        $req = [Text.Encoding]::ASCII.GetBytes("CONNECT ${Target}:443 HTTP/1.1`r`nHost: ${Target}:443`r`n`r`n")
        $stream.Write($req, 0, $req.Length)
        $buf = New-Object byte[] 128
        $read = $stream.Read($buf, 0, $buf.Length)
        if ($read -le 0) { return 'timeout' }
        $text = [Text.Encoding]::ASCII.GetString($buf, 0, $read)
        if ($text -notmatch ' 200 ') { return 'fail' }
        $ssl = New-Object System.Net.Security.SslStream($stream, $false)
        $ssl.ReadTimeout = $WaitMs
        $ssl.AuthenticateAsClient($Target)
        if (-not $ssl.IsAuthenticated) { return 'tls' }
        return 'ok'
    } catch [System.IO.IOException] {
        return 'timeout'
    } catch {
        return 'fail'
    } finally {
        $tcp.Dispose()
    }
}

function Test-WslBridge {
    param([string]$Distro, [string]$ProxyHost, [int]$ProxyPort, [int]$WaitMs)
    $sec = [Math]::Max(1, [int][Math]::Ceiling($WaitMs / 1000))
    $arg = @(
        '-d', $Distro, '-e', 'curl', '-sS', '-o', '/dev/null',
        '--connect-timeout', "$sec", '--max-time', "$sec",
        '-x', "http://${ProxyHost}:${ProxyPort}",
        '-w', '%{http_code}', 'https://example.com/'
    )
    try {
        $code = & wsl.exe @arg 2>$null
        if ($LASTEXITCODE -eq 0 -and "$code" -match '200') { return 'ok' }
        return 'fail'
    } catch {
        return 'fail'
    }
}

function Invoke-HangRegression {
    $listener = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $hangPort = ([Net.IPEndPoint]$listener.LocalEndpoint).Port
    $accepted = $listener.BeginAcceptTcpClient($null, $null)
    $result = Test-ProxyConnect -ProxyHost '127.0.0.1' -ProxyPort $hangPort -Target 'example.com' -WaitMs 400
    $cls = Get-HealthClass -DirectOk 1 -DirectFail 0 -ProxyTcp 'ok' -ProxyConnect $result -BridgeTcp 'skip' -BridgeConnect 'skip' -ProxyOk 0 -ProxyFail 1 -SingleBoth 0
    $start = Get-StartDecision -Probe 'ok' -TaskState Ready -ProcessCount 1 -Established 2 -Attempts 0 -LastAttempt ([datetime]::MinValue) -Now (Get-Date) -WindowStart ([datetime]::MinValue) -CanStart $true
    $listener.Stop()
    if ($accepted.IsCompleted) {
        try { $acceptedClient = $listener.EndAcceptTcpClient($accepted); $acceptedClient.Dispose() } catch {}
    }
    if ($result -ne 'timeout' -or $cls -ne 'proxy-wedge' -or $start -ne 'wake') {
        Write-Output ("FAIL hang result=" + $result + " class=" + $cls + " start=" + $start)
        exit 1
    }
}

if ($SelfTest) {
    $now = Get-Date '2026-01-01T12:00:00'
    $checks = @(
        @{ n = 'wedge'; e = 'proxy-wedge'; d = (Get-HealthClass -DirectOk 5 -DirectFail 0 -ProxyTcp ok -ProxyConnect timeout -BridgeTcp skip -BridgeConnect skip -ProxyOk 0 -ProxyFail 5 -SingleBoth 0) },
        @{ n = 'down'; e = 'proxy-down'; d = (Get-HealthClass -DirectOk 5 -DirectFail 0 -ProxyTcp refused -ProxyConnect refused -BridgeTcp skip -BridgeConnect skip -ProxyOk 0 -ProxyFail 0 -SingleBoth 0) },
        @{ n = 'bridge'; e = 'bridge'; d = (Get-HealthClass -DirectOk 5 -DirectFail 0 -ProxyTcp ok -ProxyConnect ok -BridgeTcp refused -BridgeConnect fail -ProxyOk 5 -ProxyFail 0 -SingleBoth 0) },
        @{ n = 'external'; e = 'external'; d = (Get-HealthClass -DirectOk 0 -DirectFail 5 -ProxyTcp ok -ProxyConnect ok -BridgeTcp skip -BridgeConnect skip -ProxyOk 0 -ProxyFail 5 -SingleBoth 0) },
        @{ n = 'single'; e = 'single-site'; d = (Get-HealthClass -DirectOk 4 -DirectFail 1 -ProxyTcp ok -ProxyConnect ok -BridgeTcp skip -BridgeConnect skip -ProxyOk 4 -ProxyFail 1 -SingleBoth 1) },
        @{ n = 'healthy'; e = 'healthy'; d = (Get-HealthClass -DirectOk 5 -DirectFail 0 -ProxyTcp ok -ProxyConnect ok -BridgeTcp ok -BridgeConnect ok -ProxyOk 5 -ProxyFail 0 -SingleBoth 0) }
    )
    $bad = @($checks | Where-Object { $_.d -ne $_.e })
    $first = Get-AlertDecision -Class 'proxy-wedge' -Previous $null
    $second = Get-AlertDecision -Class 'proxy-wedge' -Previous ([pscustomobject]@{ class = 'proxy-wedge'; streak = 1 })
    $back = Get-AlertDecision -Class 'healthy' -Previous ([pscustomobject]@{ class = 'proxy-wedge'; streak = 2 })
    $held = Get-StartDecision -Probe refused -TaskState Ready -ProcessCount 0 -Established 3 -Attempts 0 -LastAttempt ([datetime]::MinValue) -Now $now -WindowStart ([datetime]::MinValue) -CanStart $true
    $start = Get-StartDecision -Probe refused -TaskState Ready -ProcessCount 0 -Established 0 -Attempts 1 -LastAttempt $now.AddMinutes(-5) -Now $now -WindowStart $now.AddMinutes(-5) -CanStart $true
    if ($bad.Count -gt 0 -or $first.alert -or -not $second.alert -or $back.class -ne 'recovered' -or $held -ne 'wake' -or $start -ne 'start') {
        $bad | ForEach-Object { Write-Output ("FAIL " + $_.n + " got " + $_.d) }
        Write-Output ("FAIL alert first=" + $first.alert + " second=" + $second.alert + " back=" + $back.class + " held=" + $held + " start=" + $start)
        exit 1
    }
    Invoke-HangRegression
    Write-Output 'SELFTEST_OK'
    exit 0
}

$tcp = Test-TcpOpen -HostName '127.0.0.1' -LocalPort $Port -WaitMs $TimeoutMs
$proxyConnect = 'skip'
$proxyOk = 0
$proxyFail = 0
$directOk = 0
$directFail = 0
$singleBoth = 0
if ($tcp -eq 'ok') {
    $sample = Test-ProxyConnect -ProxyHost '127.0.0.1' -ProxyPort $Port -Target $Targets[0] -WaitMs $TimeoutMs
    if ($sample -eq 'timeout') {
        $second = Test-ProxyConnect -ProxyHost '127.0.0.1' -ProxyPort $Port -Target $Targets[1] -WaitMs $TimeoutMs
        if ($second -eq 'timeout') { $proxyConnect = 'timeout' } else { $proxyConnect = 'ok' }
    } else {
        $proxyConnect = 'ok'
    }
}
if ($proxyConnect -eq 'ok') {
    foreach ($target in $Targets) {
        $direct = Test-TlsDirect -Target $target -WaitMs $TimeoutMs
        $via = Test-ProxyConnect -ProxyHost '127.0.0.1' -ProxyPort $Port -Target $target -WaitMs $TimeoutMs
        if ($direct -eq 'ok') { $directOk += 1 } else { $directFail += 1 }
        if ($via -eq 'ok') { $proxyOk += 1 } else { $proxyFail += 1 }
        if ($direct -ne 'ok' -and $via -ne 'ok') { $singleBoth += 1 }
    }
} elseif ($tcp -ne 'ok') {
    $direct = Test-TlsDirect -Target $Targets[0] -WaitMs $TimeoutMs
    if ($direct -eq 'ok') { $directOk = 1 } else { $directFail = 1 }
}

$bridgeTcp = 'skip'
$bridgeConnect = 'skip'
if ($WslDistro -and $BridgeHost -and $BridgePort -gt 0 -and $proxyConnect -eq 'ok') {
    $bridgeTcp = 'ok'
    $bridgeConnect = Test-WslBridge -Distro $WslDistro -ProxyHost $BridgeHost -ProxyPort $BridgePort -WaitMs $TimeoutMs
}

$class = Get-HealthClass -DirectOk $directOk -DirectFail $directFail -ProxyTcp $tcp -ProxyConnect $proxyConnect -BridgeTcp $bridgeTcp -BridgeConnect $bridgeConnect -ProxyOk $proxyOk -ProxyFail $proxyFail -SingleBoth $singleBoth
$decision = Get-AlertDecision -Class $class -Previous (Get-LastHistory)
$recordClass = [string]$decision.class
Add-History -Class $recordClass -Streak ([int]$decision.streak) -Alert ([bool]$decision.alert) -DirectOk $directOk -ProxyOk $proxyOk

$canStart = -not [string]::IsNullOrWhiteSpace($TaskName)
$established = 0
if ($tcp -eq 'ok') {
    $established = @(Get-NetTCPConnection -LocalPort $Port -State Established -ErrorAction SilentlyContinue).Count
}
if ($class -eq 'proxy-down' -and $canStart) {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $taskState = $(if ($task) { [string]$task.State } else { 'missing' })
    $procCount = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -eq 'node.exe' -and $_.CommandLine -like '*win-forward-proxy.js*'
    }).Count
    $state = @{ attempts = 0; lastAttempt = [datetime]::MinValue; windowStart = [datetime]::MinValue }
    if (Test-Path -LiteralPath $StatePath) {
        try {
            $raw = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
            $state.attempts = [int]$raw.attempts
            if ($raw.lastAttempt) { $state.lastAttempt = [datetime]$raw.lastAttempt }
            if ($raw.windowStart) { $state.windowStart = [datetime]$raw.windowStart }
        } catch {}
    }
    $start = Get-StartDecision -Probe 'refused' -TaskState $taskState -ProcessCount $procCount -Established $established -Attempts $state.attempts -LastAttempt $state.lastAttempt -Now (Get-Date) -WindowStart $state.windowStart -CanStart $true
    if ($start -eq 'start') {
        $now = Get-Date
        $inWindow = $state.windowStart -gt [datetime]::MinValue -and (($now - $state.windowStart).TotalSeconds -lt $WindowSec)
        if (-not $inWindow) { $state.attempts = 0; $state.windowStart = $now }
        $state.attempts += 1
        $state.lastAttempt = $now
        @{
            attempts = $state.attempts
            lastAttempt = $state.lastAttempt.ToUniversalTime().ToString('o')
            windowStart = $state.windowStart.ToUniversalTime().ToString('o')
        } | ConvertTo-Json -Compress | Set-Content -LiteralPath $StatePath -Encoding ascii
        try { Start-ScheduledTask -TaskName $TaskName } catch {
            Write-Status 'start-failed' 'none' 'proxy-down'
            exit 0
        }
        Start-Sleep -Seconds 2
        $again = Test-TcpOpen -HostName '127.0.0.1' -LocalPort $Port -WaitMs $TimeoutMs
        if ($again -eq 'ok') {
            Write-Status 'recovered' 'started' 'recovered'
            exit 2
        }
        Write-Status 'start-failed' 'started' 'proxy-down'
        exit 0
    }
    if ($start -eq 'exhausted') { $recordClass = 'exhausted' }
}

$status = 'ambiguous'
switch ($recordClass) {
    'healthy' { $status = 'alive' }
    'recovered' { $status = 'recovered' }
    'proxy-wedge' { $status = 'wedge' }
    'exhausted' { $status = 'exhausted' }
    default { $status = 'ambiguous' }
}
Write-Status $status 'none' $recordClass
if ($decision.alert -or $recordClass -eq 'exhausted') { exit 0 }
exit 2
