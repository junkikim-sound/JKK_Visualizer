@echo off
rem Builds reaper_jkk_visualizer-x64.dll (Direct2D + DirectWrite) and runs C++17 core tests.
setlocal
set "VCVARS="
set "VSDEV="
set "VSWHERE=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"
if exist "%VSWHERE%" (
  for /f "usebackq tokens=*" %%I in (`"%VSWHERE%" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do (
    if exist "%%I\VC\Auxiliary\Build\vcvars64.bat" set "VCVARS=%%I\VC\Auxiliary\Build\vcvars64.bat"
    if exist "%%I\Common7\Tools\VsDevCmd.bat" set "VSDEV=%%I\Common7\Tools\VsDevCmd.bat"
  )
)
if "%VCVARS%"=="" if "%VSDEV%"=="" (
  for %%V in (18 2022 2019) do (
    for %%E in (Community Professional Enterprise BuildTools) do (
      if exist "%ProgramFiles%\Microsoft Visual Studio\%%V\%%E\VC\Auxiliary\Build\vcvars64.bat" set "VCVARS=%ProgramFiles%\Microsoft Visual Studio\%%V\%%E\VC\Auxiliary\Build\vcvars64.bat"
      if exist "%ProgramFiles(x86)%\Microsoft Visual Studio\%%V\%%E\VC\Auxiliary\Build\vcvars64.bat" set "VCVARS=%ProgramFiles(x86)%\Microsoft Visual Studio\%%V\%%E\VC\Auxiliary\Build\vcvars64.bat"
      if exist "%ProgramFiles%\Microsoft Visual Studio\%%V\%%E\Common7\Tools\VsDevCmd.bat" set "VSDEV=%ProgramFiles%\Microsoft Visual Studio\%%V\%%E\Common7\Tools\VsDevCmd.bat"
      if exist "%ProgramFiles(x86)%\Microsoft Visual Studio\%%V\%%E\Common7\Tools\VsDevCmd.bat" set "VSDEV=%ProgramFiles(x86)%\Microsoft Visual Studio\%%V\%%E\Common7\Tools\VsDevCmd.bat"
    )
  )
)
if not "%VCVARS%"=="" (
  call "%VCVARS%" >nul
) else if not "%VSDEV%"=="" (
  call "%VSDEV%" -arch=amd64 -host_arch=amd64 >nul
) else (
  echo Visual Studio C++ build tools not found.
  exit /b 1
)
cd /d "%~dp0"
if not exist bin mkdir bin
if not exist test\out mkdir test\out

cl /nologo /O2 /EHsc /MT /LD /std:c++17 /utf-8 /DUNICODE /D_UNICODE /W3 src\jkk_visualizer.cpp src\jkk_vis_win.cpp /Fo:bin\ /Fe:bin\reaper_jkk_visualizer-x64.dll /link /DLL user32.lib gdi32.lib d2d1.lib dwrite.lib winmm.lib
if errorlevel 1 exit /b 1
del /q bin\*.obj bin\*.exp bin\*.lib 2>nul

cl /nologo /O2 /EHsc /MT /std:c++17 /utf-8 /W3 test\test_vis_core.cpp /Fo:test\out\ /Fe:test\out\test_vis_core.exe
if errorlevel 1 exit /b 1
test\out\test_vis_core.exe
if errorlevel 1 exit /b 1

echo Built and verified bin\reaper_jkk_visualizer-x64.dll
