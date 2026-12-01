@echo off
rem Optimised build: build\aoc_<folder>.exe (-o:speed, no profiler).
setlocal
cd /d "%~dp0"
rem Start from an empty build folder.
if exist build rmdir /s /q build
if exist build (
    echo could not clean build\ - is the program still running?
    exit /b 1
)
mkdir build
for %%I in ("%~dp0.") do set "NAME=aoc_%%~nxI"
odin build . -out:build\%NAME%.exe -o:speed -define:PROFILE=false
if errorlevel 1 exit /b 1
echo ok - build\%NAME%.exe
