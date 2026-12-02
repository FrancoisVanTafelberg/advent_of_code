@echo off
rem Optimised build (build.cmd - which empties build\ first), then run it.
rem   run.cmd              reads input.txt
rem   run.cmd example.txt  reads example.txt
setlocal
cd /d "%~dp0"
call build.cmd || exit /b 1
for %%I in ("%~dp0.") do set "NAME=aoc_%%~nxI"
build\%NAME%.exe %*
