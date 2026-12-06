@echo off
rem ============================================================
rem  M1 Electron shell launcher (read-only viewer for an Eagle library)
rem
rem  usage:  run.cmd ["D:\path\xxx.library"]
rem          with no argument, reads the first line of library.txt
rem
rem  optional environment variables:
rem          EAGLE_M1_PYTHON   path to python interpreter
rem          EAGLE_M1_PORT     local server port (default 8770)
rem
rem  NOTE: keep this file ASCII-only. cmd.exe parses .cmd in the OEM
rem        codepage; non-ASCII bytes inside rem/echo lines can be decoded
rem        into '&' and split the line into separate commands.
rem ============================================================
setlocal
cd /d "%~dp0"

rem Some environments (incl. the DSH sandbox) set ELECTRON_RUN_AS_NODE=1,
rem which turns electron.exe into plain Node: require('electron') returns a
rem path string and `app` is undefined. Always clear it.
set "ELECTRON_RUN_AS_NODE="

rem Interpreter: EAGLE_M1_PYTHON > this dev path (if present) > PATH python > py launcher.
rem main.js version-checks whatever we hand it, so a too-old Python shows up as a dialog.
if not defined EAGLE_M1_PYTHON if exist "C:\Users\Administrator\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe" set "EAGLE_M1_PYTHON=C:\Users\Administrator\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe"
if not defined EAGLE_M1_PYTHON ( where python >nul 2>nul && set "EAGLE_M1_PYTHON=python" )
if not defined EAGLE_M1_PYTHON ( where py >nul 2>nul && set "EAGLE_M1_PYTHON=py" )
if not defined EAGLE_M1_PORT set "EAGLE_M1_PORT=8770"

set "LIB=%~1"
if defined LIB if not exist "%LIB%" goto notfound
if not exist "%~dp0node_modules\electron\dist\electron.exe" goto noelectron

rem With no argument we still launch electron: it reads library.txt itself
rem (with Node's UTF-8 reader, which avoids the cmd.exe codepage trap).
if not defined LIB goto nolib
"%~dp0node_modules\electron\dist\electron.exe" "%~dp0." "%LIB%"
goto end

:nolib
"%~dp0node_modules\electron\dist\electron.exe" "%~dp0."
goto end

:usage
echo usage: run.cmd "D:\path\xxx.library"
echo    or put the library path on one line in library.txt next to this file.
pause
exit /b 2

:notfound
echo library not found: %LIB%
pause
exit /b 2

:noelectron
echo dependencies missing. run: pnpm install   (in %~dp0)
pause
exit /b 2

:end
endlocal
