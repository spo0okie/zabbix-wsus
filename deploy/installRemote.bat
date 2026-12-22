@echo off
setlocal DisableDelayedExpansion
rem Передаём список IP одной строкой, даже если в нём несколько адресов.
if "%~1"=="" goto usage
if "%~2"=="" goto usage
if not "%~5"=="" goto usage
set "archive=%~3"
if not defined archive set "archive=zabbix-wsus.zip"
powershell.exe -NoProfile -NonInteractive -File "%~dp0installRemote.ps1" "%~1" "%~2" "%archive%" "%~4"
exit /b %errorlevel%

:usage
echo %~nx0 wsus.example.org "192.0.2.10,192.0.2.11" [zabbix-wsus.zip] [ArmsIP]
exit /b 2
