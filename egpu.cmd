@echo off
rem Launcher: egpu status | install | uninstall | detect | recover [-Force] [-DryRun] ...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Recover-eGPU.ps1" %*
exit /b %ERRORLEVEL%
