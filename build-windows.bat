@echo off
rem build-windows.bat - baut F-Droid (gepatcht), die Privileged Extension und das Magisk-Modul.
rem
rem Benutzung:   build-windows.bat [--clean] [--no-sync]
rem   --clean      vorher "gradlew clean"
rem   --no-sync    gradle\verification-metadata.xml nicht synchronisieren
rem   Umgebungsvariablen (vorher mit "set" setzen): MIN_FREE_GB (Standard 10), SKIP_NET_CHECK=1,
rem   ANDROID_SDK_ROOT, CMDLINE_TOOLS_VERSION, JAVA_HOME
rem Ergebnis:    dist\  (F-Droid-APK, Extension-APK, Magisk-ZIP)
rem Log:         build-windows.log  (bei Fehlern bitte diese Datei schicken)
rem
rem Die eigentliche Arbeit macht tools\build-windows.ps1. PowerShell ist auf Windows 10/11 vorinstalliert.
setlocal
cd /d "%~dp0"

where powershell >nul 2>&1
if errorlevel 1 (
  echo PowerShell wurde nicht gefunden. Es wird Windows 10/11 oder Windows PowerShell 5.1 benoetigt.
  goto :end_fail
)
if not exist "%~dp0tools\build-windows.ps1" (
  echo tools\build-windows.ps1 fehlt. Bitte das komplette Projekt entpacken.
  goto :end_fail
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\build-windows.ps1" %*
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" goto :end_fail
echo.
echo Fertig. Die Ergebnisse liegen im Ordner dist
goto :end_ok

:end_fail
if not defined RC set "RC=1"
echo.
echo Der Build ist fehlgeschlagen. Details stehen in build-windows.log

:end_ok
rem Bei Doppelklick bleibt das Fenster offen, damit man die Meldungen lesen kann.
echo %cmdcmdline% | find /i "%~nx0" >nul
if not errorlevel 1 pause
endlocal & exit /b %RC%
