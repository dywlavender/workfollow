@echo off
setlocal
if /I "%~1"=="--task" (
  "%~2" "%~dp0sync-repos.mjs"
) else (
  node "%~dp0sync-repos.mjs" %*
)
exit /b %errorlevel%
