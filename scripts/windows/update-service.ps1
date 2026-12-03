# Updates an installed twbs service to this release, the one this script
# is in. The installed copy keeps its data\ and log\ (users, API tokens,
# access log) and its cookie. Every release has this script in its root
# folder.
#
# Build the new release (rebar3 as prod release), then, from a PowerShell
# opened with "Run as administrator", in the project folder:
#
#   powershell -ExecutionPolicy Bypass -File _build\prod\rel\twbs\update-service.ps1
#
# -Target is the installed copy, C:\ProgramData\twbs unless given. It
#   - stops the service,
#   - moves the installed bin\, lib\ and releases\ (and erts-*\ if ERTS
#     changes) to previous\, replacing what an earlier update left there,
#   - copies this release's in their place, with the installed cookie,
#   - starts the service and waits for /healthz. A new twbs or ERTS
#     version changes the service's name or start program, and erlsrv
#     keeps its own copy of vm.args, so after any of those changes the
#     old service is removed and install-service.ps1 installs the new one.
# To go back: run uninstall-service.ps1, move the folders in previous\
# back in place of the new ones, and run install-service.ps1.
# What it does goes to update.log in the installed copy.

param([string]$Target = 'C:\ProgramData\twbs')

$ErrorActionPreference = 'Stop'
$source = (Resolve-Path $PSScriptRoot).Path
$Target = (Resolve-Path $Target).Path
if ($source -eq $Target) { throw "Run the update-service.ps1 of the new release, not the installed one in $Target." }

# The ERTS and twbs versions of a release, from start_erl.data ("16.2 0.4.0").
function Read-Release($root)
{
    $file = Join-Path $root 'releases\start_erl.data'
    if (-not (Test-Path $file)) { throw "$root is not a twbs release: it has no releases\start_erl.data" }
    $erts, $version = (Get-Content $file).Trim() -split '\s+'
    @{Erts = $erts; Version = $version}
}

# Waits until no program from Root is running but epmd (which outlives
# the node, and is handled separately).
function Wait-Stopped($root)
{
    foreach ($i in 1..30) {
        $running = Get-CimInstance Win32_Process |
            Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith("$root\") -and $_.Name -ne 'epmd.exe' }
        if (-not $running) { return }
        Start-Sleep -Seconds 1
    }
    throw "twbs in $root is still running 30 s after the service was stopped"
}

function Wait-Healthy
{
    foreach ($i in 1..30) {
        try {
            Invoke-WebRequest 'http://127.0.0.1:8080/healthz' -UseBasicParsing -TimeoutSec 2 | Out-Null
            return $true
        }
        catch { Start-Sleep -Seconds 1 }
    }
    $false
}

Start-Transcript -Path (Join-Path $Target 'update.log') -Force | Out-Null
try {
    $old = Read-Release $Target
    $new = Read-Release $source
    $oldService = "twbs_$($old.Version)"
    $oldErlsrv = Join-Path $Target "erts-$($old.Erts)\bin\erlsrv.exe"
    $ertsChanged = $old.Erts -ne $new.Erts
    "Updating $Target from twbs $($old.Version) (ERTS $($old.Erts)) to $($new.Version) (ERTS $($new.Erts))"

    if (-not (Get-CimInstance Win32_Service | Where-Object { $_.DisplayName -eq $oldService })) {
        throw "There is no service $oldService to update: install with install-service.ps1."
    }

    # The installed cookie, kept so whatever already uses it still works.
    $cookie = $null
    $oldArgs = [IO.File]::ReadAllText((Join-Path $Target "releases\$($old.Version)\vm.args"))
    if ($oldArgs -match '(?m)^-setcookie\s+(\S+)') { $cookie = $Matches[1] }
    $keepCookie = $cookie -and $cookie -ne 'REPLACE_WITH_A_RANDOM_COOKIE'

    # The new vm.args as it will be installed, with the installed cookie.
    $nextArgs = [IO.File]::ReadAllText((Join-Path $source "releases\$($new.Version)\vm.args"))
    if ($keepCookie) { $nextArgs = $nextArgs -replace '(?m)^-setcookie\s+\S+', "-setcookie $cookie" }

    # erlsrv copies the node's name and vm.args into the service when it is
    # installed, so a changed vm.args needs a new service, as does a new
    # twbs or ERTS version.
    $argsChanged = ($oldArgs -replace '\r', '') -ne ($nextArgs -replace '\r', '')
    if ($argsChanged) { 'vm.args has changed: the service will be installed again' }
    $reinstall = $ertsChanged -or $old.Version -ne $new.Version -or $argsChanged

    & $oldErlsrv stop $oldService
    Wait-Stopped $Target
    if ($reinstall) {
        & $oldErlsrv remove $oldService
        "Removed the service $oldService"
    }

    # epmd runs from ERTS's folder: it has to go before that folder can move.
    if ($ertsChanged) {
        Get-CimInstance Win32_Process |
            Where-Object { $_.Name -eq 'epmd.exe' -and $_.ExecutablePath -and $_.ExecutablePath.StartsWith("$Target\") } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    }

    $previous = Join-Path $Target 'previous'
    if (Test-Path $previous) { Remove-Item -Recurse -Force $previous }
    New-Item -ItemType Directory $previous | Out-Null
    $folders = @('bin', 'lib', 'releases')
    $oldFolders = $folders + @(if ($ertsChanged) { "erts-$($old.Erts)" })
    $newFolders = $folders + @(if ($ertsChanged) { "erts-$($new.Erts)" })
    foreach ($folder in $oldFolders) { Move-Item (Join-Path $Target $folder) $previous }
    "Moved $($oldFolders -join ', ') to $previous"
    foreach ($folder in $newFolders) { Copy-Item -Recurse (Join-Path $source $folder) (Join-Path $Target $folder) }
    Copy-Item -Force (Join-Path $source '*.ps1') $Target
    "Copied $($newFolders -join ', ') and the scripts from $source"

    if ($keepCookie) {
        [IO.File]::WriteAllText((Join-Path $Target "releases\$($new.Version)\vm.args"), $nextArgs)
        'Kept the installed cookie'
    }

    if ($reinstall) {
        # In its own PowerShell: it keeps its own transcript, install.log.
        & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Target 'install-service.ps1')
        if ($LASTEXITCODE -ne 0) { throw "install-service.ps1 failed: see $(Join-Path $Target 'install.log')" }
    }
    else {
        & $oldErlsrv start $oldService
        if (Wait-Healthy) { "twbs $($new.Version) is answering on http://localhost:8080/" }
        else { "twbs did not answer on port 8080 within 30 s: see log\, and previous\ to go back" }
    }
}
finally {
    Stop-Transcript | Out-Null
}
