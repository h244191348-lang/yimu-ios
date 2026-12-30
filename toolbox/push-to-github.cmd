@echo off
REM ASCII ONLY. CMD parses this file as ANSI - non-ASCII comments can break commands.
REM Push this project to GitHub so the cloud macOS runner can build the ipa.
cd /d "%~dp0.."
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0push-to-github.ps1"
echo.
pause
