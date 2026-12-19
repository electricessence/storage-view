#Requires -Version 7
# install.ps1 -- Install storage-view so it runs from any folder.
# Usage: pwsh install.ps1 [-Destination folder] [-NoPath]
#        pwsh install.ps1 -Uninstall [-Destination folder]
# Output: what was copied and changed
# Exit:   0 on success; 1 on error
#
# Copies the scripts into one folder and puts that folder on your
# PATH, for your user only; no administrator rights are needed.
# Windows: the user PATH. Linux and macOS: a marked line in your
# PowerShell profile. Run it again to update.

param(
    [string]$Destination = '',
    [switch]$NoPath,
    [switch]$Uninstall
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$files = 'storage-view.ps1', 'storage-view-ui.ps1', 'storage-view-scan.ps1', 'storage-view-screen.ps1', 'LICENSE'
$marker = '# added by storage-view install.ps1'

if (-not $Destination) {
    $Destination = if ($IsWindows) { Join-Path $env:LOCALAPPDATA 'Programs\storage-view' }
    else { Join-Path $HOME '.local/share/storage-view' }
}
$Destination = [System.IO.Path]::TrimEndingDirectorySeparator(
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination))
if ($Destination -eq $PSScriptRoot) {
    [Console]::Error.WriteLine("Error: the destination is the folder being installed from: $Destination")
    exit 1
}

# Add or remove the folder in the Windows user PATH. The value is
# read and written unexpanded, so entries such as %USERPROFILE%\bin
# stay as they are.
function Set-UserPath([string]$Folder, [bool]$Present) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
    try {
        $old = [string]$key.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
        $kind = if ($old) { $key.GetValueKind('Path') } else { 'ExpandString' }
        $entries = @($old -split ';' | Where-Object { $_ })
        $others = @($entries | Where-Object { $_.TrimEnd('\') -ne $Folder })
        if ($Present -eq ($others.Count -lt $entries.Count)) { return $false }
        if ($Present) { $others += $Folder }
        $key.SetValue('Path', ($others -join ';'), $kind)
    } finally { $key.Dispose() }
    # Deleting a variable that is not there changes nothing, but
    # tells running programs to read the environment again.
    # [NullString], because $null arrives as "" and would create it.
    [Environment]::SetEnvironmentVariable('STORAGE_VIEW_REFRESH', [NullString]::Value, 'User')
    return $true
}

# The same for Linux and macOS, as a line in the profile.
function Set-ProfilePath([string]$Folder, [bool]$Present) {
    $file = $PROFILE.CurrentUserAllHosts
    $lines = @()
    if (Test-Path -LiteralPath $file) { $lines = @(Get-Content -LiteralPath $file) }
    $others = @($lines | Where-Object { -not $_.EndsWith($marker) })
    if (-not $Present -and $others.Count -eq $lines.Count) { return $false }
    if ($Present) {
        $quoted = $Folder.Replace("'", "''")
        $others += "`$env:PATH += [IO.Path]::PathSeparator + '$quoted'  $marker"
    }
    [void](New-Item -ItemType Directory -Force (Split-Path -Parent $file))
    Set-Content -LiteralPath $file -Value $others
    return $true
}

function Set-StorageViewPath([bool]$Present) {
    $changed = if ($IsWindows) { Set-UserPath $Destination $Present } else { Set-ProfilePath $Destination $Present }
    # This session too, for when the script is run from a prompt.
    $sep = [System.IO.Path]::PathSeparator
    $now = @($env:PATH -split $sep | Where-Object { $_ -and $_ -ne $Destination })
    if ($Present) { $now += $Destination }
    $env:PATH = $now -join $sep
    return $changed
}

if ($Uninstall) {
    # Only the files this script installs: never a whole folder,
    # which may hold other things.
    foreach ($name in $files) {
        $file = Join-Path $Destination $name
        if (Test-Path -LiteralPath $file -PathType Leaf) { Remove-Item -LiteralPath $file -Force }
    }
    $left = (Test-Path -LiteralPath $Destination) -and @(Get-ChildItem -LiteralPath $Destination -Force).Count -gt 0
    if ($left) {
        Write-Output "Removed storage-view from $Destination. Other files are there, so the folder and PATH stay."
        exit 0
    }
    if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination }
    if (-not $NoPath) { [void](Set-StorageViewPath $false) }
    Write-Output "Removed storage-view from $Destination."
    exit 0
}

[void](New-Item -ItemType Directory -Force $Destination)
foreach ($name in $files) {
    $to = Join-Path $Destination $name
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $to -Force
    # A downloaded copy is marked as from the internet, which can
    # stop it running.
    if (-not $IsLinux) { Unblock-File -LiteralPath $to }
}
Write-Output "Installed storage-view to $Destination."
if (-not $NoPath) {
    if (Set-StorageViewPath $true) { Write-Output 'Added that folder to your PATH.' }
    Write-Output 'In a new PowerShell terminal, run: storage-view -Interactive'
}
exit 0
