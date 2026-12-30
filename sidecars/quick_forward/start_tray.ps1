param(
    [switch]$Restart,
    [switch]$Stop,
    [switch]$Status
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$runtimePath = Join-Path $env:USERPROFILE '.gemini\antigravity\plugin_data\wecom-quick-forward\runtime.json'

function Get-RuntimeInfo {
    if (-not (Test-Path $runtimePath)) { return $null }
    try { return Get-Content $runtimePath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $null }
}

if ($Status) {
    $rt = Get-RuntimeInfo
    if (-not $rt) {
        Write-Output 'STATUS: STOPPED'
        exit 0
    }
    try {
        $resp = Invoke-RestMethod -Uri ("http://127.0.0.1:" + $rt.port + "/api/ping") -Headers @{ Authorization = "Bearer " + $rt.token } -TimeoutSec 2
        Write-Output ("STATUS: RUNNING pid=" + $rt.pid + " port=" + $rt.port + " isSidecar=" + $resp.isSidecar + " source=" + $resp.source)
    } catch {
        Write-Output 'STATUS: STALE (process not responding)'
    }
    exit 0
}

if ($Stop -or $Restart) {
    $rt = Get-RuntimeInfo
    if ($rt -and $rt.port -and $rt.token) {
        try {
            Invoke-RestMethod -Method Post -Uri ("http://127.0.0.1:" + $rt.port + "/api/shutdown") -Headers @{ Authorization = "Bearer " + $rt.token } -Body '{}' -ContentType 'application/json' -TimeoutSec 2 | Out-Null
            Start-Sleep -Milliseconds 700
        } catch {}
    }
    if ($Stop) {
        Write-Output 'STOPPED'
        exit 0
    }
}

$vbsPath = Join-Path $here 'start_tray.vbs'
$launched = $false
try {
    $shell = New-Object -ComObject Shell.Application
    $shell.ShellExecute('wscript.exe', ('"' + $vbsPath + '"'), $here, '', 0)
    $launched = $true
} catch {
    $launched = $false
}

if (-not $launched) {
    $nodeExe = (Get-Command node -ErrorAction Stop).Source
    $serverJs = Join-Path $here 'server.js'
    $oldAddr = $env:ANTIGRAVITY_LS_ADDRESS
    $oldCsrf = $env:ANTIGRAVITY_CSRF_TOKEN
    $env:ANTIGRAVITY_LS_ADDRESS = ''
    $env:ANTIGRAVITY_CSRF_TOKEN = ''
    try {
        Start-Process -FilePath $nodeExe -ArgumentList @($serverJs) -WorkingDirectory $here -WindowStyle Hidden
    } finally {
        $env:ANTIGRAVITY_LS_ADDRESS = $oldAddr
        $env:ANTIGRAVITY_CSRF_TOKEN = $oldCsrf
    }
}

Start-Sleep -Milliseconds 1500
$rt = Get-RuntimeInfo
if ($rt) {
    Write-Output ("STARTED pid=" + $rt.pid + " port=" + $rt.port)
} else {
    Write-Output 'LAUNCHED (initializing...)'
}
