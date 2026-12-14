@echo off
rem Builds UE4SS + PDCoopCore. build.bat [Game__Shipping__Win64 | Game__Dev__Win64]
setlocal
set MODE=%1
if "%MODE%"=="" set MODE=Game__Shipping__Win64
call "C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat" >nul || exit /b 1
set PATH=C:\PDCoop\tools\buildtools\cmake-3.31.12-windows-x86_64\bin;C:\PDCoop\tools\buildtools\ninja;%USERPROFILE%\.cargo\bin;%PATH%
cd /d %~dp0 || exit /b 1
if not exist build_%MODE%\build.ninja cmake -B build_%MODE% -G Ninja -DCMAKE_BUILD_TYPE=%MODE% || exit /b 2
cmake --build build_%MODE% --target PDCoopCore netbench || exit /b 3
echo BUILD OK %MODE%
