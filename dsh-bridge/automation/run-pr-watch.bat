@echo off
setlocal
if /I "%~1"=="--task" (
  "%~2" "%~dp0pr-watcher.mjs"
) else (
  node "%~dp0pr-watcher.mjs" %*
)
exit /b %errorlevel%
