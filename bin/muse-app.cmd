@echo off
rem muse-app login            one-time sign-in window (your Muse account; the robot never types a password)
rem muse-app ask --task "..." --out file [--topic name] [--thread-url url]    send one task to Muse in a hidden Chrome and wait for its done phrase
if /i "%~1"=="login" goto login
if /i "%~1"=="ask" goto ask
echo Usage: muse-app login ^| muse-app ask --task "..." --out file [--topic name] [--thread-url url]
exit /b 2
:login
node "%~dp0..\muse-app\login.mjs"
exit /b %errorlevel%
:ask
node "%~dp0..\muse-app\ask.mjs" %2 %3 %4 %5 %6 %7 %8 %9
exit /b %errorlevel%
