@echo off
REM =============================================================================
REM IMPORTANT: Windows Setup's /PostOOBE switch REQUIRES this file to be named
REM EXACTLY "setupcomplete.cmd" (per Microsoft docs: "Local file path or UNC
REM network path to a file named setupcomplete.cmd, or to a folder that
REM contains setupcomplete.cmd."). Do NOT rename this file.
REM
REM Invoked automatically by Windows Setup (setup.exe /PostOOBE) once the new OS
REM completes OOBE/specialize processing. Creates a marker file that
REM Update-UpgradeStatus.ps1 watches for to know the upgrade has reached the
REM Second Boot (OOBE) phase, then immediately runs the status-update script so
REM the registry and configured status JSON reflect it right away. The
REM persistent artifact path is recorded by Start-TargetUpgrade.ps1.
REM =============================================================================

powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $root=(Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\OSUpgradeAutomation' -Name ArtifactRoot -ErrorAction Stop).ArtifactRoot; if (-not $root) { throw 'ArtifactRoot is missing; cannot run the Setup completion hook.' }; & (Join-Path $root 'Scripts\Update-UpgradeStatus.ps1') -CompletionHook OOBE"
exit /b %errorlevel%
