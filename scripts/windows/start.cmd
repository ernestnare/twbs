@echo off
:: Double-click to run twbs from this release folder, in this window: see
:: start.ps1. Type q(). to stop it. If it can't start, the window stays
:: open so the error can be read.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start.ps1" %*
if errorlevel 1 pause
