@echo off
rem Atalho para tools\release.ps1 (funciona no cmd e no PowerShell).
pwsh -NoLogo -NoProfile -File "%~dp0release.ps1" %*
exit /b %errorlevel%
