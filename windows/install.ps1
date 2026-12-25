<#
.SYNOPSIS
  Builds Hammerdeck and installs it for this user, apart from the checkout.
.DESCRIPTION
  Installs to %LOCALAPPDATA%\Programs\Hammerdeck with a Start menu entry. Run it again to
  update. Settings, logs and usage data live elsewhere and are never touched.
  Needs the .NET 10 SDK to build, and its Desktop Runtime (part of the SDK) to run.
.PARAMETER StartAtLogin
  Also start Hammerdeck at sign-in. Without it, "Start at login" stays as it is; if it was
  on for another copy, it moves to the installed one.
.PARAMETER Uninstall
  Remove the installed copy, its Start menu entry and its sign-in entry.
#>
param([switch]$StartAtLogin, [switch]$Uninstall)

$ErrorActionPreference = 'Stop'

$target   = Join-Path $env:LOCALAPPDATA 'Programs\Hammerdeck'
$staging  = "$target.new.$PID"
$previous = "$target.old.$PID"
$inventory = '.hammerdeck-files'
$unexpected = 'The installer stopped because the folder {0} contains files it cannot confirm it installed. Nothing was removed. Move extra files to a safe location.'
$exe      = Join-Path $target 'Hammerdeck.exe'
$shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'Hammerdeck.lnk'

# Inside a packaged (MSIX) app, such as a terminal in one, Windows sends AppData writes to
# that app's private copy: the installed files would be invisible to everything else.
Add-Type -Namespace HammerdeckInstall -Name Package -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
public static extern int GetCurrentPackageFullName(ref int length, System.Text.StringBuilder name);
'@
$length = 0
$APPMODEL_ERROR_NO_PACKAGE = 15700
if ([HammerdeckInstall.Package]::GetCurrentPackageFullName([ref]$length, $null) -ne $APPMODEL_ERROR_NO_PACKAGE) {
    throw 'This shell runs inside a packaged app. Run the script from a PowerShell window opened from the Start menu.'
}

function Invoke-Hammerdeck([string]$Path, [string[]]$Arguments) {
    # Start-Process, because "&" does not wait for a program that has no console.
    (Start-Process -FilePath $Path -ArgumentList $Arguments -Wait -PassThru).ExitCode
}

# Children first, so deleting an empty directory never deletes a late-arriving file.
function Get-InstallItems([string]$Dir) {
    $root = Get-Item -LiteralPath $Dir -Force
    if ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw ($unexpected -f $Dir) }
    foreach ($item in $root.EnumerateFileSystemInfos()) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw ($unexpected -f $Dir) }
        if ($item -is [IO.DirectoryInfo]) { Get-InstallItems $item.FullName }
        $item
    }
}

function Assert-InstallOnly([string]$Dir, [string[]]$NewFiles, [switch]$Remove) {
    $items = @(Get-InstallItems $Dir)
    $files = @($items | ForEach-Object { $_.FullName.Substring($Dir.Length + 1) })
    if ($files -contains $inventory) {
        $known = @(Get-Content -LiteralPath (Join-Path $Dir $inventory) -Encoding UTF8) + $inventory
    } elseif ($NewFiles) {
        # An installation without an inventory may only contain files the new build ships.
        $known = $NewFiles
    } else {
        throw "No inventory was found in $Dir for this old version. To uninstall safely, update it first."
    }
    if ($files -notcontains 'Hammerdeck.exe' -or ($files | Where-Object { $known -notcontains $_ })) {
        throw ($unexpected -f $Dir)
    }
    if ($Remove) {
        foreach ($item in $items) { $item.Delete() }
        [IO.Directory]::Delete($Dir)
    }
}

# The sign-in entry's command, or nothing when there is none or Task Manager has it off.
function Get-LoginCommand {
    $base = 'HKCU:\Software\Microsoft\Windows\CurrentVersion'
    $command = (Get-ItemProperty "$base\Run" -ErrorAction SilentlyContinue).Hammerdeck
    $state = (Get-ItemProperty "$base\Explorer\StartupApproved\Run" -ErrorAction SilentlyContinue).Hammerdeck
    if ($command -and -not ($state -and ($state[0] -band 1))) { $command }
}

if ($Uninstall) {
    if (-not (Test-Path $exe)) { 'Hammerdeck is not installed.'; return }
    Assert-InstallOnly $target
    if ((Invoke-Hammerdeck $exe '--quit') -ne 0) { throw 'Hammerdeck is still running. Quit it from its tray menu, then run this again.' }
    # Quit can flush usage records into a custom folder inside the installation.
    Assert-InstallOnly $target
    $run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    $entry = (Get-ItemProperty $run -ErrorAction SilentlyContinue).Hammerdeck
    if ($entry -and $entry.StartsWith("`"$exe`"", 'OrdinalIgnoreCase')) { [void](Invoke-Hammerdeck $exe '--start-at-login', 'off') }
    Assert-InstallOnly $target -Remove
    if (Test-Path $shortcut) { Remove-Item $shortcut }
    "Removed. Your settings and logs are still in $env:APPDATA\Hammerdeck."
    return
}

# Build beside the target, so a failed build changes nothing.
if (Test-Path -LiteralPath $previous) { throw ($unexpected -f $previous) }
New-Item -ItemType Directory -Path $staging | Out-Null
dotnet publish (Join-Path $PSScriptRoot 'src\HammerdeckWin\HammerdeckWin.csproj') -c Release -o $staging --nologo -v quiet
if ($LASTEXITCODE -ne 0) { throw 'The build failed; nothing was changed.' }
# The Lua platform. The Swift sources beside it are the macOS app's.
robocopy (Join-Path $PSScriptRoot '..\app') (Join-Path $staging 'app') *.lua *.json /S /NJH /NJS /NFL /NDL /NP | Out-Null
if ($LASTEXITCODE -ge 8) { throw 'Copying app/ failed; nothing was changed.' }
foreach ($needed in 'Hammerdeck.exe', 'lua\boot.lua', 'app\loader.lua') {
    if (-not (Test-Path (Join-Path $staging $needed))) { throw "$needed is missing from the build; nothing was changed." }
}
$newFiles = @(Get-InstallItems $staging | ForEach-Object { $_.FullName.Substring($staging.Length + 1) })
Set-Content -LiteralPath (Join-Path $staging $inventory) -Value $newFiles -Encoding UTF8

try {
    if (Test-Path -LiteralPath $target) { Assert-InstallOnly $target $newFiles }
    # One copy runs at a time, whichever folder it was started from.
    if ((Invoke-Hammerdeck (Join-Path $staging 'Hammerdeck.exe') '--quit') -ne 0) {
        throw 'Hammerdeck is still running. Quit it from its tray menu, then run this again.'
    }
    if (Test-Path -LiteralPath $target) {
        Assert-InstallOnly $target $newFiles
        Move-Item -LiteralPath $target -Destination $previous
    }
    Move-Item $staging $target
}
catch {
    if (-not (Test-Path $target) -and (Test-Path $previous)) {
        Move-Item $previous $target
        if (Test-Path $exe) { explorer.exe $exe }
    }
    if (Test-Path -LiteralPath $staging) { Assert-InstallOnly $staging -Remove }
    throw
}

if ($StartAtLogin -or (Get-LoginCommand)) { [void](Invoke-Hammerdeck $exe '--start-at-login', 'on') }

$link = (New-Object -ComObject WScript.Shell).CreateShortcut($shortcut)
$link.TargetPath = $exe
$link.WorkingDirectory = $target
$link.Save()

explorer.exe $exe   # started by Explorer, so closing this window does not end it
if (Test-Path -LiteralPath $previous) {
    Assert-InstallOnly $previous $newFiles -Remove
}
"Installed to $target"
"Start at login: $(if (Get-LoginCommand) { 'on' } else { 'off' })"
