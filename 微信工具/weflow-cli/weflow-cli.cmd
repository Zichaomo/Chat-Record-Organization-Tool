@echo off
setlocal
set "PATH=%~dp0.weflow-cli\venv\Scripts;%PATH%"
if not "%~1"=="" goto run

node "%~dp0node_modules\weflow-cli\cli.cjs" --help
set "weflowExitCode=%errorlevel%"
echo.
pause
exit /b %weflowExitCode%

:run
node "%~dp0node_modules\weflow-cli\cli.cjs" %*
exit /b %errorlevel%
