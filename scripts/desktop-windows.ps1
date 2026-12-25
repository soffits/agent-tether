<#
.SYNOPSIS
  Desktop driver (cua-driver, https://github.com/trycua/cua) for a Windows tether target.
  Windows PowerShell 5.1 compatible.

.DESCRIPTION
  desktop-windows.ps1 install [-SignedInBrowser] [-Version X.Y.Z]
  desktop-windows.ps1 status
  desktop-windows.ps1 uninstall

  install: installs the release, or updates to it when an older one is there, turns telemetry
  and the update check off, and registers the logon task `cua-driver-serve`, which runs the
  driver inside the signed-in desktop session (the tether shell itself is in session 0, which
  has no desktop). An elevated shell registers it with RunLevel Highest, so it can also drive
  elevated windows; a normal shell registers it with RunLevel Limited.
  An existing task keeps its settings.

.PARAMETER SignedInBrowser
  Let the driver attach to the user's running, signed-in browser. Off by default.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0, Mandatory = $true)]
    [ValidateSet('install', 'status', 'uninstall')]
    [string]$Action,
    [switch]$SignedInBrowser,
    [string]$Version = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$env:DO_NOT_TRACK = '1'
$UpdateCheckSwitch = 'CUA_DRIVER_RS_UPDATE_CHECK'
[Environment]::SetEnvironmentVariable($UpdateCheckSwitch, 'false', 'Process')

$TaskName = 'cua-driver-serve'
$Driver = Join-Path $env:LOCALAPPDATA 'Programs\Cua\cua-driver\bin\cua-driver.exe'
$Source = 'https://raw.githubusercontent.com/trycua/cua'
$Releases = 'https://github.com/trycua/cua/releases/download'
$CurrentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$IsAdmin = ([System.Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)

function Write-TetherLog([string]$Message) { Write-Output "agent-tether: $Message" }

function Save-Url([string]$Url, [string]$Path) {
    for ($i = 1; ; $i++) {
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $Path
            return
        } catch {
            if ($i -ge 3) { throw "could not download ${Url}: $($_.Exception.Message)" }
            Start-Sleep -Seconds 2
        }
    }
}

function Save-ReleaseScript([string]$Name, [string]$Release) {
    $sums = Join-Path $Work 'SHA256SUMS'
    $path = Join-Path $Work $Name
    Save-Url "$Releases/cua-driver-rs-v$Release/SHA256SUMS" $sums
    Save-Url "$Releases/cua-driver-rs-v$Release/$Name" $path
    $line = @(Get-Content -LiteralPath $sums | Where-Object { ($_ -split '\s+')[1] -eq $Name })
    if ($line.Count -ne 1 -or ($line[0] -split '\s+')[0] -ne (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash) {
        throw "$Name does not match the checksum of release $Release"
    }
    return $path
}

function Invoke-Script([string]$Path, [string[]]$Arguments) {
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Path @Arguments 2>&1 | ForEach-Object { "$_" } | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "$(Split-Path -Leaf $Path) failed with exit code $LASTEXITCODE" }
    } finally {
        $ErrorActionPreference = $saved
    }
}

function Invoke-Driver([string[]]$Arguments) {
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Driver @Arguments 2>$null
        return @{ Output = ($out -join "`n"); Code = $LASTEXITCODE }
    } finally {
        $ErrorActionPreference = $saved
    }
}

function Get-InstalledVersion {
    if (-not (Test-Path -LiteralPath $Driver)) { return '' }
    return ((Invoke-Driver @('--version')).Output -split '\s+')[-1]
}

function Get-LatestVersion {
    $path = Join-Path $Work 'latest'
    Save-Url "$Source/main/libs/cua-driver/scripts/install.ps1" $path
    $match = [regex]::Match([IO.File]::ReadAllText($path), '(?m)^\$Script:CuaDriverRsBakedVersion = "([0-9.]+)"')
    return $match.Groups[1].Value
}

function Get-DriverTask {
    return Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
}

function Register-DriverTask {
    $serve = 'serve'
    if ($SignedInBrowser) { $serve = 'serve --grant existing-profile' }
    $level = 'Limited'
    if ($IsAdmin) { $level = 'Highest' }
    $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\conhost.exe" `
        -Argument "--headless `"$Driver`" $serve" -WorkingDirectory $env:USERPROFILE
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $CurrentUser
    $principal = New-ScheduledTaskPrincipal -UserId $CurrentUser -LogonType Interactive -RunLevel $level
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit (New-TimeSpan -Hours 0)
    Register-ScheduledTask -Force -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
        -Settings $settings -Description 'cua-driver desktop driver, installed by agent-tether' | Out-Null
}

function Test-SignedIn {
    return [bool]@(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" | Where-Object {
            $owner = Invoke-CimMethod -InputObject $_ -MethodName GetOwner
            "$($owner.Domain)\$($owner.User)" -eq $CurrentUser
        }).Count
}

function Test-DriverRunning {
    return (Invoke-Driver @('status')).Code -eq 0
}

function Install-Driver {
    $have = Get-InstalledVersion
    $release = $Version
    if (-not $release) { $release = Get-LatestVersion }
    if ($release -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') { throw 'could not tell which release to install' }
    $taskXml = ''
    if ((Get-DriverTask) -and -not $SignedInBrowser) { $taskXml = Export-ScheduledTask -TaskName $TaskName }
    if ($have -eq $release) {
        Write-TetherLog "cua-driver $release is already installed"
    } else {
        Write-TetherLog "installing cua-driver $release (installed: $(if ($have) { $have } else { 'none' }))"
        $installer = Save-ReleaseScript 'install.ps1' $release
        Save-Url "$Source/cua-driver-rs-v$release/libs/cua-driver/scripts/_install-common.psm1" (Join-Path $Work '_install-common.psm1')
        $env:CUA_DRIVER_RS_VERSION = $release
        Invoke-Script $installer @('-NoConnect', '-NoTest', '-NoAutoStart', '-NoPathUpdate')
        if ((Get-InstalledVersion) -ne $release) { throw "the installer ended without installing $release" }
    }
    if ((Invoke-Driver @('telemetry', 'disable')).Code -ne 0) { throw 'could not turn telemetry off' }
    [Environment]::SetEnvironmentVariable($UpdateCheckSwitch, 'false', 'User')
    if ($taskXml) {
        Register-ScheduledTask -Force -TaskName $TaskName -Xml $taskXml | Out-Null
    } else {
        Register-DriverTask
    }
    if (Test-SignedIn) {
        Invoke-Driver @('stop') | Out-Null
        Stop-ScheduledTask -TaskName $TaskName
        Start-ScheduledTask -TaskName $TaskName
        for ($i = 0; -not (Test-DriverRunning); $i++) {
            if ($i -ge 20) { throw 'installed, but the driver did not start; see: cua-driver doctor' }
            Start-Sleep -Seconds 1
        }
    } else {
        Write-TetherLog 'nobody is signed in; the driver starts at the next sign-in'
    }
    Show-Status
}

function Show-Status {
    $have = Get-InstalledVersion
    if (-not $have) {
        Write-Output 'DRIVER=missing'
        return
    }
    Write-Output "DRIVER=$have"
    $task = Get-DriverTask
    $browser = 'off'
    if (-not $task) {
        Write-Output 'SERVICE=missing'
    } else {
        if ($task.Actions[0].Arguments -match 'existing-profile') { $browser = 'on' }
        if (Test-DriverRunning) { Write-Output 'SERVICE=running' }
        elseif (Test-SignedIn) { Write-Output 'SERVICE=stopped' }
        else { Write-Output 'SERVICE=waiting for sign-in' }
    }
    Write-Output "SIGNED_IN_BROWSER=$browser"
    $telemetry = 'on'
    if ((Invoke-Driver @('telemetry', 'status', '--json')).Output -match '"enabled":\s*false') { $telemetry = 'off' }
    Write-Output "TELEMETRY=$telemetry"
}

function Uninstall-Driver {
    $have = Get-InstalledVersion
    if (-not $have) {
        Write-TetherLog 'cua-driver is not installed'
        return
    }
    $env:CUA_DRIVER_RS_UNINSTALL_FORCE = '1'
    Invoke-Script (Save-ReleaseScript 'uninstall.ps1' $have) @()
    if (Get-DriverTask) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false }
    [Environment]::SetEnvironmentVariable($UpdateCheckSwitch, $null, 'User')
}

$Work = Join-Path ([IO.Path]::GetTempPath()) "agent-tether-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $Work | Out-Null
try {
    switch ($Action) {
        'install' { Install-Driver }
        'status' { Show-Status }
        'uninstall' { Uninstall-Driver }
    }
} finally {
    Remove-Item -Recurse -Force -LiteralPath $Work -ErrorAction SilentlyContinue
}
