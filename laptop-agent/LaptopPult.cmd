@echo off
rem Run the agent in a visible console (for testing). Close the window to stop it.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0LaptopPult.ps1" %*
pause
