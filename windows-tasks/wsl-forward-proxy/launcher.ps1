# Starts win-forward-proxy.js with node from PATH and waits until it exits.
# The listener is always 127.0.0.1. No machine paths are embedded.
# ASCII on purpose: Windows PowerShell 5.1 reads BOM-less UTF-8 as ANSI.

param(
    [int]$Port = 27890,
    [int]$ConnectTimeoutMs = 10000,
    [int]$MaxActive = 64
)

$ErrorActionPreference = 'Stop'
$node = Get-Command node -ErrorAction Stop
$script = Join-Path $PSScriptRoot 'win-forward-proxy.js'
if (-not (Test-Path -LiteralPath $script)) { throw 'win-forward-proxy.js is missing next to this launcher.' }

$env:FORWARD_PROXY_PORT = "$Port"
$env:FORWARD_PROXY_CONNECT_TIMEOUT_MS = "$ConnectTimeoutMs"
$env:FORWARD_PROXY_MAX_ACTIVE = "$MaxActive"
Remove-Item Env:FORWARD_PROXY_HOST -ErrorAction SilentlyContinue

& $node.Source $script
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }

$base = $env:LOCALAPPDATA
if (-not $base) { $base = $env:TEMP }
if ($base) {
    $log = Join-Path $base 'win-forward-proxy-exit.log'
    $line = '{"event":"launcher-exit","code":' + [int]$rc + '}'
    Add-Content -LiteralPath $log -Value $line -Encoding ascii
}

exit $rc
