@echo off
rem Optimised build: build\cache_size_checker.exe. Run it from anywhere:
rem   build\cache_size_checker.exe <input file> <type> [<type> ...] [options]
rem   build\cache_size_checker.exe --help
setlocal
cd /d "%~dp0"
rem Start from an empty build folder: nothing stale left over.
if exist build rmdir /s /q build
if exist build (
    echo could not clean build\ - is the program still running?
    exit /b 1
)
mkdir build
odin build . -out:build\cache_size_checker.exe -o:speed
if errorlevel 1 exit /b 1
echo ok - build\cache_size_checker.exe
