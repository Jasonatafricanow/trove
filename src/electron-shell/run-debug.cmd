@echo off
rem Same as run.cmd but exposes Chrome DevTools Protocol on port 9333 so the
rem renderer can be measured/driven deterministically (tools\cdp_eval.js).
rem Keep this file ASCII-only: cmd.exe parses .cmd in the OEM codepage.
setlocal
cd /d "%~dp0"
set "ELECTRON_RUN_AS_NODE="
rem Interpreter: EAGLE_M1_PYTHON > this dev path (if present) > PATH python > py launcher.
rem main.js version-checks whatever we hand it, so a too-old Python shows up as a dialog.
if not defined EAGLE_M1_PYTHON if exist "C:\Users\Administrator\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe" set "EAGLE_M1_PYTHON=C:\Users\Administrator\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe"
if not defined EAGLE_M1_PYTHON ( where python >nul 2>nul && set "EAGLE_M1_PYTHON=python" )
if not defined EAGLE_M1_PYTHON ( where py >nul 2>nul && set "EAGLE_M1_PYTHON=py" )
if not defined EAGLE_M1_PORT set "EAGLE_M1_PORT=8770"
set "LIB=%~1"
if not exist "%~dp0node_modules\electron\dist\electron.exe" goto noelectron
if defined LIB (
  "%~dp0node_modules\electron\dist\electron.exe" --remote-debugging-port=9333 "%~dp0." "%LIB%"
) else (
  "%~dp0node_modules\electron\dist\electron.exe" --remote-debugging-port=9333 "%~dp0."
)
exit /b 0
:noelectron
echo electron.exe not found
pause
exit /b 2
