#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('baseline', 'before-placement', 'placement', 'delivery-camera', 'delivery-return',
        'shift-photo', 'selfie', 'scan', 'offline-capture', 'network-restored', 'reopen')]
    [string] $Phase = 'baseline',
    [ValidateRange(1, 15)]
    [int] $Samples = 1,
    [ValidateRange(2, 10)]
    [int] $IntervalSeconds = 2,
    [string] $AdbPath = 'adb',
    [string] $Serial
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$package = 'ru.ozon.magistral'
$adbCommand = Get-Command -Name $AdbPath -CommandType Application -ErrorAction SilentlyContinue
if ($null -eq $adbCommand) {
    throw 'ADB executable unavailable. Specify -AdbPath or add platform-tools to PATH.'
}
$adb = $adbCommand.Source

$deviceArguments = @()
if ($Serial) {
    $deviceArguments = @('-s', $Serial)
}

function Read-Adb {
    param([string[]] $ArgumentList)

    # Keep raw output in memory and return generic errors to avoid disclosing identifiers.
    $ErrorActionPreference = 'Continue'
    $PSNativeCommandUseErrorActionPreference = $false
    $lines = @(& $adb @deviceArguments @ArgumentList 2>$null)
    [pscustomobject] @{
        Ok = ($LASTEXITCODE -eq 0)
        Text = $lines -join "`n"
    }
}

function Get-CameraState {
    param([string] $Dump)

    $active = [regex]::Match($Dump, '(?m)^Active Camera Clients:[ \t]*\r?\n(?<clients>\[\]|\[\r?\n[\s\S]*?^\])[ \t]*\r?$')
    if (-not $active.Success) { return 'unknown' }
    $clients = $active.Groups['clients'].Value
    if ($clients -eq '[]') { return 'idle' }
    $target = 'Client Package Name:[ \t]*' + [regex]::Escape($package) + '(?=\s*[,)]|\s*$)'
    if ($clients -cmatch $target) { return 'magistral' }
    if ($clients -cmatch 'Client Package Name:[ \t]*\S+') { return 'other-visible' }
    return 'unknown'
}

$device = Read-Adb -ArgumentList @('get-state')
if (-not $device.Ok -or $device.Text.Trim() -ne 'device') {
    throw 'One authorized device is required. With several devices, select one using -Serial.'
}

$installed = Read-Adb -ArgumentList @('shell', 'pm', 'path', $package)
if (-not $installed.Ok -or $installed.Text -notmatch '(?m)^package:') {
    throw 'Magistral was not found for the current Android user or the package query failed.'
}

$metadata = Read-Adb -ArgumentList @('shell', 'dumpsys', '-t', '3', 'package', $package)
if (-not $metadata.Ok) { $metadata.Text = '' }
$version = [regex]::Match($metadata.Text, '(?m)^\s*versionName=(\d+(?:\.\d+){1,3})[ \t]*\r?$')
$code = [regex]::Match($metadata.Text, '(?m)^\s*versionCode=(\d+)(?:\s|$)')
$api = Read-Adb -ArgumentList @('shell', 'getprop', 'ro.build.version.sdk')
$sdk = $null
if ($api.Ok -and $api.Text.Trim() -match '^\d{1,3}$') {
    $sdk = [int] $api.Text.Trim()
}

for ($sample = 1; $sample -le $Samples; $sample++) {
    $started = [DateTimeOffset]::UtcNow
    # Return only the active-client section from the phone, excluding camera event history.
    $camera = Read-Adb -ArgumentList @('shell', "dumpsys -t 3 media.camera | sed -n '/^Active Camera Clients:/,/^Allowed user IDs:/p'")
    $ended = [DateTimeOffset]::UtcNow

    $state = 'unknown'
    if ($camera.Ok) {
        $state = Get-CameraState -Dump $camera.Text
    }
    [pscustomobject] [ordered] @{
        utc = $started.ToString('o')
        durationMs = [int] ($ended - $started).TotalMilliseconds
        phase = $Phase
        sample = $sample
        androidApi = $sdk
        versionName = $version.Groups[1].Value
        versionCode = $code.Groups[1].Value
        cameraClient = $state
    } | ConvertTo-Json -Compress

    if ($sample -lt $Samples) { Start-Sleep -Seconds $IntervalSeconds }
}
