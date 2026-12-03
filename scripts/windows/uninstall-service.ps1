# Stops the twbs Windows service and removes it. Every release has this
# script in its root folder. From a PowerShell opened with "Run as
# administrator":
#
#   powershell -ExecutionPolicy Bypass -File C:\ProgramData\twbs\uninstall-service.ps1
#
# The folder, with its data\ and log\, stays where it is.

$ErrorActionPreference = 'Stop'
$twbs = Join-Path $PSScriptRoot 'bin\twbs.cmd'
& $twbs stop
& $twbs uninstall
