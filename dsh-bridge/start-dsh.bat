@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-dsh.ps1" %*
if errorlevel 1 (
  echo.
  echo DSH bridge failed to start. Check the error above.
  pause
  exit /b 1
)
