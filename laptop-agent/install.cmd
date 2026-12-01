@echo off
rem Adds the agent to Windows autostart (hidden window) and starts it now.
rem To remove from autostart, delete the "LaptopPult" shortcut in shell:startup (Win+R -> shell:startup).
set "PS1=%~dp0LaptopPult.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "$s = (New-Object -ComObject WScript.Shell).CreateShortcut([Environment]::GetFolderPath('Startup') + '\LaptopPult.lnk');" ^
  "$s.TargetPath = 'powershell.exe';" ^
  "$s.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"%PS1%\"';" ^
  "$s.WorkingDirectory = '%~dp0';" ^
  "$s.WindowStyle = 7;" ^
  "$s.Save()"
start "" powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%PS1%"
echo LaptopPult added to autostart and started. Log: %~dp0LaptopPult.log
pause
