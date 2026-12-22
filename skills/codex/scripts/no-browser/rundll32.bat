@echo off
rem Windows counterpart of `open` in this directory. agy.exe opens its Google login page with
rem "rundll32 url.dll,FileProtocolHandler <url>", found through PATH, where our scripts put this
rem directory first. Nothing here may open a browser. A login attempt also ends agy at once.
echo rundll32: blocked, background Gemini runs never open apps or a browser 1>&2
rem %3 is the URL (cmd splits "url.dll,FileProtocolHandler" at the comma). Never use %* here: a quoted
rem URL inside it would let cmd run whatever follows an "&".
set "NO_BROWSER_URL=%~3"
setlocal EnableDelayedExpansion
if /i not "!NO_BROWSER_URL:~0,28!"=="https://accounts.google.com/" exit /b 1
rem Stop only the agy.exe that started this script (its parent or grandparent).
powershell.exe -NoProfile -NonInteractive -Command "$id = $PID; foreach ($i in 1..3) { $p = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $id); if (-not $p) { break }; if ($p.Name -eq 'agy.exe') { Stop-Process -Id $id -Force; break }; $id = $p.ParentProcessId }" >nul 2>&1
exit /b 1
