@echo off
setlocal DisableDelayedExpansion
set "OPEN_ARG=--open"
if /I "%~1"=="--no-open" set "OPEN_ARG="
if defined MOONMIGRATELAB_PYTHON (
  if exist "%MOONMIGRATELAB_PYTHON%" (
    "%MOONMIGRATELAB_PYTHON%" -I -B -c "import sqlite3,sys; assert sys.version_info >= (3,11) and sqlite3.sqlite_version_info >= (3,37)" >nul 2>nul
    if not errorlevel 1 (
      "%MOONMIGRATELAB_PYTHON%" -I -B "%~dp0demo_sqlite.py" %OPEN_ARG%
      if errorlevel 1 goto failed
      exit /b 0
    )
  )
)
for /d %%P in ("%LOCALAPPDATA%\Programs\Python\Python*") do (
  if exist "%%P\python.exe" (
    "%%P\python.exe" -I -B -c "import sqlite3,sys; assert sys.version_info >= (3,11) and sqlite3.sqlite_version_info >= (3,37)" >nul 2>nul
    if not errorlevel 1 (
      "%%P\python.exe" -I -B "%~dp0demo_sqlite.py" %OPEN_ARG%
      if errorlevel 1 goto failed
      exit /b 0
    )
  )
)
for /f "delims=" %%P in ('where.exe python.exe 2^>nul') do (
  if /I not "%%~dpP"=="%LOCALAPPDATA%\Microsoft\WindowsApps\" (
    "%%P" -I -B -c "import sqlite3,sys; assert sys.version_info >= (3,11) and sqlite3.sqlite_version_info >= (3,37)" >nul 2>nul
    if not errorlevel 1 (
      "%%P" -I -B "%~dp0demo_sqlite.py" %OPEN_ARG%
      if errorlevel 1 goto failed
      exit /b 0
    )
  )
)
echo Python 3.11+ with SQLite 3.37+ was not found.
:failed
echo Demo did not complete. See RUN.txt for direct Python commands.
if /I not "%~1"=="--no-open" pause
exit /b 1