@echo off
rem Builds secfiles.exe (Zig 0.17+) and, if Inno Setup is installed, the installer.
setlocal
cd /d "%~dp0.."

zig build -Drelease -Dtarget=x86_64-windows || (echo Build failed. & exit /b 1)
echo Built zig-out\bin\secfiles.exe

where iscc >nul 2>nul || (echo Inno Setup ^(iscc^) not found, skipping the installer. & exit /b 0)
iscc windows\setup.iss || (echo Installer build failed. & exit /b 1)
