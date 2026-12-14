@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0stop-dsh.ps1" %*
if errorlevel 1 (
  echo.
  echo Failed to stop DSH bridge. Check the error above.
  pause
  exit /b 1
)
