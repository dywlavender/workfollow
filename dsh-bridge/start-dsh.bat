@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-dsh.ps1" %*
if errorlevel 1 (
  echo.
  echo DSH 桥接服务启动失败，请检查上方错误信息。
  pause
  exit /b 1
)
