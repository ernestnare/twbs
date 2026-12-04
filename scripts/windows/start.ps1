# Runs a twbs release in this console window, with an Erlang shell: type
# q(). to stop it. Every release has this script, and start.cmd to run it
# with a double-click, in its root folder. For twbs in the background,
# starting with Windows, use install-service.ps1 instead.
#
# Before starting it
#   - replaces the placeholder cookie in vm.args with a random one,
#   - writes erts-<version>\bin\erl.ini, which tells erl.exe where the
#     release is (bin\twbs.cmd does this for its own commands; its
#     console command needs werl.exe, which OTP 26 and later don't have),
#   - creates data\api_tokens with a random token for /api, unless it
#     exists.
# The node keeps its data and logs in data\ and log\ here.

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

# The release's version and its ERTS folder, from start_erl.data ("16.2 0.4.0").
$erts, $version = (Get-Content (Join-Path $root 'releases\start_erl.data')).Trim() -split '\s+'
$bin = Join-Path $root "erts-$erts\bin"
$rel = Join-Path $root "releases\$version"
$vmargs = Join-Path $rel 'vm.args'

# A cookie anyone can read in the repository would let them run code on
# the node.
$text = [IO.File]::ReadAllText($vmargs)
if ($text.Contains('REPLACE_WITH_A_RANDOM_COOKIE')) {
    $bytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $cookie = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    [IO.File]::WriteAllText($vmargs, $text.Replace('REPLACE_WITH_A_RANDOM_COOKIE', $cookie))
    'Replaced the placeholder cookie with a random one'
}

# Written every time, so the folder can be moved or copied.
$ini = "[erlang]`r`nBindir=$($bin.Replace('\', '\\'))`r`nProgname=erl.exe`r`nRootdir=$($root.Replace('\', '\\'))`r`n"
[IO.File]::WriteAllText((Join-Path $bin 'erl.ini'), $ini)

# A token for /api, so the API works from the start. It goes to the file
# only, not to the screen.
New-Item -ItemType Directory -Force (Join-Path $root 'data') | Out-Null
$tokens = Join-Path $root 'data\api_tokens'
if (-not (Test-Path $tokens)) {
    $bytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $token = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    [IO.File]::WriteAllText($tokens, "# Bearer tokens for /api, one per line.`r`n$token`r`n")
    "Created $tokens with a random API token"
}

Set-Location $root
& (Join-Path $bin 'erl.exe') -boot (Join-Path $rel 'start') -config (Join-Path $rel 'sys.config') -args_file $vmargs @args
exit $LASTEXITCODE
