@echo off
rem Runs clone.sh from cmd or PowerShell, through Git Bash (part of Git for Windows).
rem   cmd:         clone mysite --update
rem   PowerShell:  .\clone mysite --update
setlocal

rem --- Find Git Bash
rem     Not plain "bash": on many PCs that is WSL's bash, a separate Linux system
rem     where your SSH keys and Docker setup don't match.
set "GITBASH="
for /f "delims=" %%G in ('where git 2^>nul') do if not defined GITBASH call :try "%%~dpG..\bin\bash.exe"
if not defined GITBASH call :try "%ProgramFiles%\Git\bin\bash.exe"
if not defined GITBASH call :try "%ProgramFiles(x86)%\Git\bin\bash.exe"
if not defined GITBASH call :try "%LocalAppData%\Programs\Git\bin\bash.exe"

if not defined GITBASH (
  echo.
  echo STOPPED: Git for Windows is not installed. This script runs in its Git Bash.
  echo          Install it from https://git-scm.com/download/win, then open a new window.
  exit /b 1
)

rem --- Run clone.sh. Forward slashes, so bash can work out which folder it is in.
set "SCRIPT=%~dp0clone.sh"
set "SCRIPT=%SCRIPT:\=/%"
"%GITBASH%" "%SCRIPT%" %*
exit /b %ERRORLEVEL%

:try
if exist "%~1" set "GITBASH=%~f1"
exit /b 0
