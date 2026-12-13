#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('baseline', 'before-placement', 'placement', 'delivery-camera', 'delivery-return',
        'shift-photo', 'selfie', 'scan', 'offline-capture', 'network-restored', 'reopen',
        'scanner-open', 'scanner-home', 'scanner-return', 'scanner-closed')]
    [string] $Phase = 'baseline',
    [ValidateRange(1, 15)]
    [int] $Samples = 1,
    [ValidateRange(1, 60)]
    [int] $IntervalSeconds = 2,
    [ValidateRange(1, 120)]
    [int] $DumpsysTimeoutSeconds = 15,
    [ValidateRange(2, 180)]
    [int] $AdbTimeoutSeconds = 22,
    [switch] $Watch,
    [switch] $MarkPhases,
    [string] $AdbPath = 'adb',
    [string] $Serial
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($AdbTimeoutSeconds -le $DumpsysTimeoutSeconds) {
    throw 'Set -AdbTimeoutSeconds greater than -DumpsysTimeoutSeconds.'
}
if ($MarkPhases -and -not $Watch) {
    throw 'Use -MarkPhases with -Watch.'
}
if ($MarkPhases) {
    try {
        $null = [Console]::KeyAvailable
    }
    catch {
        throw 'Phase keys require an interactive PowerShell console. Run without -MarkPhases in other hosts.'
    }
}

$package = 'ru.ozon.magistral'
$adbCommand = Get-Command -Name $AdbPath -CommandType Application -ErrorAction SilentlyContinue
if ($null -eq $adbCommand) {
    throw 'ADB executable unavailable. Specify -AdbPath or add platform-tools to PATH.'
}
$deviceArguments = @()
if ($Serial) {
    $deviceArguments = @('-s', $Serial)
}

function Read-Adb {
    param([string[]] $ArgumentList)

    # .NET Framework has ProcessStartInfo.Arguments, without ArgumentList.
    $quoted = foreach ($argument in ($deviceArguments + $ArgumentList)) {
        '"' + (($argument -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
    }
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo.FileName = $adbCommand.Source
    $process.StartInfo.Arguments = $quoted -join ' '
    $process.StartInfo.UseShellExecute = $false
    $process.StartInfo.CreateNoWindow = $true
    $process.StartInfo.RedirectStandardOutput = $true
    $process.StartInfo.RedirectStandardError = $true
    $timeoutMs = $AdbTimeoutSeconds * 1000
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $started = $false
    try {
        try {
            $started = $process.Start()
        }
        catch {
            return [pscustomobject] @{ Issue = 'adb-start-failed'; Text = ''; ErrorText = '' }
        }
        if (-not $started) {
            return [pscustomobject] @{ Issue = 'adb-start-failed'; Text = ''; ErrorText = '' }
        }

        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($timeoutMs)) {
            return [pscustomobject] @{ Issue = 'adb-timeout'; Text = ''; ErrorText = '' }
        }
        $remaining = [Math]::Max(0, $timeoutMs - [int] $timer.ElapsedMilliseconds)
        if (-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]] @($stdout, $stderr), $remaining)) {
            return [pscustomobject] @{ Issue = 'adb-timeout'; Text = ''; ErrorText = '' }
        }

        $issue = ''
        if ($process.ExitCode -ne 0) { $issue = 'adb-failed' }
        [pscustomobject] @{ Issue = $issue; Text = $stdout.Result; ErrorText = $stderr.Result }
    }
    finally {
        if ($started -and -not $process.HasExited) {
            try { $process.Kill() } catch [InvalidOperationException] { }
        }
        $process.Dispose()
    }
}

function Get-AdbIssue {
    param($Result)

    if ($Result.Issue -ne 'adb-failed') { return $Result.Issue }
    switch -Regex ($Result.ErrorText + "`n" + $Result.Text) {
        'more than one device|more than one emulator' { return 'multiple-devices' }
        '\bunauthorized\b' { return 'device-unauthorized' }
        '\boffline\b' { return 'device-offline' }
        'no devices|device .* not found' { return 'device-not-found' }
        'awk: (not found|inaccessible)' { return 'dump-unavailable' }
        default { return 'adb-failed' }
    }
}

$issueText = @{
    'adb-start-failed' = 'Could not start ADB. Check -AdbPath.'
    'adb-timeout' = 'ADB reached the host timeout. Check the connection or raise -AdbTimeoutSeconds.'
    'adb-failed' = 'ADB returned an error. Check that the selected device is connected.'
    'multiple-devices' = 'Several devices are connected. Select a device using -Serial.'
    'device-unauthorized' = 'Unlock the phone and authorize this computer for ADB.'
    'device-offline' = 'ADB reports the phone offline. Check the cable or connection.'
    'device-not-found' = 'ADB did not find the selected phone. Check the connection and -Serial.'
    'dump-timeout' = 'Android camera diagnostics reached the device timeout. Raise both timeout values if needed.'
    'dump-unavailable' = 'Android did not allow the camera service dump or the service is unavailable.'
    'unrecognized-format' = 'The camera service did not return a recognizable active client state.'
}

$device = Read-Adb -ArgumentList @('get-state')
$deviceIssue = Get-AdbIssue $device
if ($deviceIssue) { throw $issueText[$deviceIssue] }
if ($device.Text.Trim() -ne 'device') {
    throw 'The selected phone is not ready for ADB. Check its connection and authorization.'
}

$installed = Read-Adb -ArgumentList @('shell', 'pm', 'list', 'packages', '--user', 'current', $package)
$installIssue = Get-AdbIssue $installed
if ($installIssue) { throw $issueText[$installIssue] }
if ($installed.Text -notmatch ('(?m)^package:' + [regex]::Escape($package) + '\s*$')) {
    throw 'Magistral was not found for the current Android user.'
}

# Limit the package dump on Android to software version fields.
$metadataProbe = "dumpsys -t $DumpsysTimeoutSeconds package $package | grep -E '^[[:space:]]*version(Name|Code)='"
$metadata = Read-Adb -ArgumentList @('shell', $metadataProbe)
if ($metadata.Issue) { $metadata.Text = '' }
$version = [regex]::Match($metadata.Text, '(?m)^\s*versionName=(\d+(?:\.\d+){1,3})[ \t]*\r?$')
$code = [regex]::Match($metadata.Text, '(?m)^\s*versionCode=(\d+)(?:\s|$)')
$api = Read-Adb -ArgumentList @('shell', 'getprop', 'ro.build.version.sdk')
$sdk = $null
if (-not $api.Issue -and $api.Text.Trim() -match '^\d{1,3}$') {
    $sdk = [int] $api.Text.Trim()
}

# Android emits only a fixed state or error token. Camera history and other package
# names stay on the device. Match the bracketed AOSP and unbracketed MIUI sections.
$cameraProbe = @'
dumpsys -t __SECONDS__ media.camera 2>&1 | awk '
/^[[:space:]*]*(SERVICE .* DUMP TIMEOUT|DUMP OF SERVICE .* TIMED OUT|Error dumping service info.*(timed out|TIMEOUT))/ { timed_out = 1 }
/^[[:space:]]*(Permission Denial:|[Pp]ermission denied|[Cc]an.t find service:|Error dumping service info)/ { unavailable = 1 }
/^[[:space:]]*Active Camera Clients:/ {
    active = 1
    if ($0 ~ /:[[:space:]]*\[\][[:space:]]*$/) empty = 1
    next
}
active && /^[[:space:]]*(Allowed user IDs:|==|Camera service events)/ { active = 0; next }
active && /^[[:space:]]*\[\][[:space:]]*$/ { empty = 1; next }
active && /^[[:space:]]*\][[:space:]]*$/ { active = 0; next }
active && match($0, /Client Package Name:[[:space:]]*[[:alnum:]_.:]+/) {
    name = substr($0, RSTART, RLENGTH)
    sub(/^Client Package Name:[[:space:]]*/, "", name)
    if (name == "ru.ozon.magistral") target = 1
    else other = 1
}
END {
    if (timed_out) print "dump-timeout"
    else if (unavailable) print "dump-unavailable"
    else if (target) print "magistral"
    else if (other) print "other-visible"
    else if (empty) print "idle"
    else print "unrecognized-format"
}'
'@
$cameraProbe = $cameraProbe.Replace('__SECONDS__', "$DumpsysTimeoutSeconds").Replace("`r", '')

$phaseKeys = @{
    D0 = 'baseline'
    D1 = 'scanner-open'
    D2 = 'scanner-home'
    D3 = 'scanner-return'
    D4 = 'scanner-closed'
}
if ($MarkPhases) {
    Write-Host 'Phase keys: 0 baseline, 1 scanner open, 2 Home, 3 recents, 4 scanner closed. Q stops.'
}
$run = $true
$sample = 0
do {
    $sample++
    $startedAt = [DateTimeOffset]::UtcNow
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $camera = Read-Adb -ArgumentList @('shell', $cameraProbe)
    $observedAt = [DateTimeOffset]::UtcNow
    $state = 'unknown'
    $issue = Get-AdbIssue $camera
    if (-not $issue) {
        $token = $camera.Text.Trim()
        switch -CaseSensitive ($token) {
            { $_ -in 'magistral', 'idle', 'other-visible' } { $state = $token }
            { $_ -in 'dump-timeout', 'dump-unavailable' } { $issue = $token }
            default { $issue = 'unrecognized-format' }
        }
    }

    [pscustomobject] [ordered] @{
        record = 'sample'
        utc = $startedAt.ToString('o')
        observedAtUtc = $observedAt.ToString('o')
        durationMs = $timer.ElapsedMilliseconds
        phase = $Phase
        sample = $sample
        androidApi = $sdk
        versionName = $version.Groups[1].Value
        versionCode = $code.Groups[1].Value
        cameraClient = $state
        issue = $issue
        message = $issueText[$issue]
    } | ConvertTo-Json -Compress

    if (-not $Watch -and $sample -ge $Samples) { break }
    if ($MarkPhases) {
        $pause = [Diagnostics.Stopwatch]::StartNew()
        do {
            while ([Console]::KeyAvailable) {
                $key = [Console]::ReadKey($true).Key.ToString()
                if ($key -eq 'Q') { $run = $false; break }
                if ($phaseKeys.ContainsKey($key)) {
                    $Phase = $phaseKeys[$key]
                    [pscustomobject] [ordered] @{
                        record = 'marker'
                        utc = [DateTimeOffset]::UtcNow.ToString('o')
                        phase = $Phase
                    } | ConvertTo-Json -Compress
                }
            }
            if ($run) { Start-Sleep -Milliseconds 100 }
        } while ($run -and $pause.ElapsedMilliseconds -lt ($IntervalSeconds * 1000))
    }
    else {
        Start-Sleep -Seconds $IntervalSeconds
    }
} while ($run)
