@echo off
rem Dev build: unoptimised (-o:none), debug info, profiler on - every
rem prof_scope() is timed and the table is printed at exit (profile.odin).
rem   run_dev.cmd              reads input.txt
rem   run_dev.cmd example.txt  reads example.txt
setlocal
cd /d "%~dp0"
rem Start from an empty build folder.
if exist build rmdir /s /q build
if exist build (
    echo could not clean build\ - is the program still running?
    exit /b 1
)
mkdir build
for %%I in ("%~dp0.") do set "NAME=aoc_%%~nxI_dev"
odin build . -out:build\%NAME%.exe -o:none -debug -define:PROFILE=true
if errorlevel 1 exit /b 1
build\%NAME%.exe %*
