@echo off
setlocal
if /I "%~1"=="--task" (
  "%~2" "%~dp0nightly-review.mjs"
) else (
  node "%~dp0nightly-review.mjs" %*
)
exit /b %errorlevel%
