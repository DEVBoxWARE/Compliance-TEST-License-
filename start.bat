@echo off
setlocal
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0instalar_ubnt.ps1" %*
set RC=%ERRORLEVEL%
echo.
if "%RC%"=="0" (echo Terminado correctamente.) else (echo Terminado con errores. Codigo: %RC%)
pause
exit /b %RC%
