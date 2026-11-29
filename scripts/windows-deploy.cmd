@echo off
rem Windows cmd.exe shim for agents that cannot call PowerShell directly.
rem The real work is in windows-deploy.ps1; it runs the Bash stage inside WSL2.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0windows-deploy.ps1" %*
exit /b %ERRORLEVEL%
