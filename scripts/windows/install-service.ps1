# Installs a twbs release as a Windows service running as LocalService,
# and starts it. Every release has this script in its root folder.
#
# Put the release (rebar3 as prod release, then copy _build\prod\rel\twbs)
# somewhere only administrators can change, such as C:\ProgramData\twbs,
# then, from a PowerShell opened with "Run as administrator":
#
#   powershell -ExecutionPolicy Bypass -File C:\ProgramData\twbs\install-service.ps1
#
# It
#   - replaces the placeholder cookie in vm.args with a random one,
#   - locks the folder down: administrators and SYSTEM own it, LocalService
#     may read it and write only to data\ and log\, other users get
#     nothing (vm.args holds the cookie),
#   - creates data\api_tokens with a random token for /api, unless it
#     exists,
#   - stops an Erlang node (werl or erl) holding port 8080,
#   - installs the service, set to start with Windows, run as
#     LocalService, and restart the node if it dies,
#   - gives erlsrv's registry key for the service, which holds a copy of
#     vm.args, the folder's rights,
#   - starts it and waits for /healthz.
# What it does goes to install.log next to it.

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$account = 'NT AUTHORITY\LocalService'

Start-Transcript -Path (Join-Path $root 'install.log') -Force | Out-Null
try {
    # The release's version and its ERTS folder, from start_erl.data ("16.2 0.4.0").
    $erts, $version = (Get-Content (Join-Path $root 'releases\start_erl.data')).Trim() -split '\s+'
    $service = "twbs_$version"
    $twbs = Join-Path $root 'bin\twbs.cmd'
    $erlsrv = Join-Path $root "erts-$erts\bin\erlsrv.exe"

    # A cookie anyone can read in the repository would let them run code
    # on the node.
    $vmargs = Join-Path $root "releases\$version\vm.args"
    $text = [IO.File]::ReadAllText($vmargs)
    if ($text.Contains('REPLACE_WITH_A_RANDOM_COOKIE')) {
        $bytes = New-Object byte[] 32
        [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $cookie = -join ($bytes | ForEach-Object { $_.ToString('x2') })
        [IO.File]::WriteAllText($vmargs, $text.Replace('REPLACE_WITH_A_RANDOM_COOKIE', $cookie))
        'Replaced the placeholder cookie with a random one'
    }

    # Who may do what in the folder.
    foreach ($dir in 'data', 'log') { New-Item -ItemType Directory -Force (Join-Path $root $dir) | Out-Null }
    icacls $root /setowner '*S-1-5-32-544' /T /C /Q | Out-Null
    icacls $root /reset /T /C /Q | Out-Null
    icacls $root /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-19:(OI)(CI)RX' /Q | Out-Null
    foreach ($dir in 'data', 'log') { icacls (Join-Path $root $dir) /grant '*S-1-5-19:(OI)(CI)M' /Q | Out-Null }
    'Folder locked down: administrators and SYSTEM full, LocalService read (write in data\ and log\)'

    # A token for /api, so the API works from the start. It goes to the
    # file only (which takes data\'s rights), not to the screen or the log.
    $tokens = Join-Path $root 'data\api_tokens'
    if (-not (Test-Path $tokens)) {
        $bytes = New-Object byte[] 32
        [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $token = -join ($bytes | ForEach-Object { $_.ToString('x2') })
        [IO.File]::WriteAllText($tokens, "# Bearer tokens for /api, one per line.`r`n$token`r`n")
        "Created $tokens with a random API token"
    }

    # Port 8080 must be free: an Erlang node (werl or erl) holding it is
    # stopped; anything else is left alone, and the install stops.
    $owners = Get-NetTCPConnection -LocalPort 8080 -State Listen -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty OwningProcess -Unique
    foreach ($id in $owners) {
        $process = Get-Process -Id $id
        if ($process.ProcessName -match '^w?erl$') {
            "Stopping $($process.ProcessName) (process $id), which holds port 8080"
            Stop-Process -Id $id -Force
            Start-Sleep -Seconds 2
        }
        else {
            throw "Port 8080 is used by $($process.ProcessName) (process $id); stop it first."
        }
    }

    & $twbs install
    & $erlsrv set $service -onfail restart_always
    $installed = Get-CimInstance Win32_Service | Where-Object { $_.DisplayName -eq $service }
    $change = @{StartMode = 'Automatic'; StartName = $account; StartPassword = ''}
    $result = Invoke-CimMethod -InputObject $installed -MethodName Change -Arguments $change
    if ($result.ReturnValue -ne 0) { throw "Couldn't set the service to run as $account (error $($result.ReturnValue))" }

    # erlsrv keeps its own copy of vm.args, cookie included, in a registry
    # key that every user can read until it gets the folder's rights.
    # LocalService reads it when the service starts.
    $key = Get-ChildItem 'HKLM:\SOFTWARE\Ericsson\Erlang\ErlSrv' |
        ForEach-Object { Join-Path $_.PSPath $service } | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $key) { throw "erlsrv's registry key for $service isn't under HKLM:\SOFTWARE\Ericsson\Erlang\ErlSrv" }
    $rights = Get-Acl $key
    $rights.SetAccessRuleProtection($true, $false)
    foreach ($rule in @($rights.Access)) { [void]$rights.RemoveAccessRuleSpecific($rule) }
    foreach ($grant in @(@('S-1-5-18', 'FullControl'), @('S-1-5-32-544', 'FullControl'), @('S-1-5-19', 'ReadKey'))) {
        $sid = New-Object Security.Principal.SecurityIdentifier $grant[0]
        $rights.AddAccessRule((New-Object Security.AccessControl.RegistryAccessRule $sid, $grant[1], 'ContainerInherit', 'None', 'Allow'))
    }
    Set-Acl $key $rights
    "Registry key locked down: administrators and SYSTEM full, LocalService read"

    & $twbs start

    $answered = $false
    foreach ($i in 1..30) {
        try {
            Invoke-WebRequest 'http://127.0.0.1:8080/healthz' -UseBasicParsing -TimeoutSec 2 | Out-Null
            $answered = $true
            break
        }
        catch { Start-Sleep -Seconds 1 }
    }
    if ($answered) { "twbs is answering on http://localhost:8080/" }
    else { "twbs did not answer on port 8080 within 30 s: see log\ and the service's status" }
    Get-CimInstance Win32_Service | Where-Object { $_.DisplayName -eq $service } |
        Format-Table DisplayName, State, StartMode, StartName -AutoSize
}
finally {
    Stop-Transcript | Out-Null
}
