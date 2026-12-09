@echo off
rem build-windows.bat - baut F-Droid (gepatcht, normale Android-Version UND Android-TV-Version),
rem die Privileged Extension und das Magisk-Modul.
rem
rem Benutzung:   build-windows.bat [--clean] [--no-sync] [--no-tv]
rem   --clean      vorher "gradlew clean"
rem   --no-sync    gradle\verification-metadata.xml nicht synchronisieren
rem   --no-tv      Android-TV-Version nicht bauen (spart Zeit)
rem   Umgebungsvariablen (vorher mit "set" setzen): MIN_FREE_GB (Standard 10), SKIP_NET_CHECK=1,
rem   ANDROID_SDK_ROOT, CMDLINE_TOOLS_VERSION, CMDLINE_TOOLS_SHA256, JAVA_HOME, NO_PAUSE=1
rem Ergebnis:    dist\  (F-Droid-APK, F-Droid-TV-APK, Extension-APK, Magisk-ZIP)
rem Log:         build-windows.log  (bei Fehlern bitte diese Datei schicken)
rem
rem Die eigentliche Arbeit macht tools\build-windows.ps1 (Windows PowerShell 5.1 reicht).
setlocal EnableExtensions
title F-Droid Build (Windows)

rem ---- Projektordner. pushd statt cd, damit auch Netzwerk-/UNC-Pfade funktionieren.
set "RC=1"
pushd "%~dp0" >nul 2>&1
if errorlevel 1 goto :no_dir
set "ROOT=%CD%"
set "LOG=%ROOT%\build-windows.log"
> "%LOG%" echo [%date% %time%] build-windows.bat gestartet

echo.
echo ===== F-Droid Build fuer Windows =====
echo Projektordner: "%ROOT%"
>> "%LOG%" echo Projektordner: "%ROOT%"

if not exist "%ROOT%\tools\build-windows.ps1" goto :no_ps1

rem ---- PowerShell mit vollem Pfad suchen (nicht auf PATH verlassen).
set "PS_EXE="
if exist "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" set "PS_EXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not defined PS_EXE for /f "delims=" %%I in ('where powershell.exe 2^>nul') do if not defined PS_EXE set "PS_EXE=%%I"
if not defined PS_EXE for /f "delims=" %%I in ('where pwsh.exe 2^>nul') do if not defined PS_EXE set "PS_EXE=%%I"
if not defined PS_EXE goto :no_ps

echo PowerShell: "%PS_EXE%"
>> "%LOG%" echo PowerShell: "%PS_EXE%"
echo.
echo Starte den Build. Beim ersten Mal dauert das 10 bis 30 Minuten.
echo Bitte dieses Fenster NICHT schliessen ...

"%PS_EXE%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\tools\build-windows.ps1" %*
set "RC=%ERRORLEVEL%"
>> "%LOG%" echo [%date% %time%] PowerShell beendet mit Exit-Code %RC%
if "%RC%"=="0" goto :done_ok
goto :done_fail

:done_ok
echo.
echo Fertig. Die Ergebnisse liegen im Ordner dist
rem Bei Doppelklick bleibt das Fenster offen, damit man die Meldungen lesen kann.
if defined NO_PAUSE goto :end
echo %cmdcmdline% | "%SystemRoot%\System32\find.exe" /i "%~nx0" >nul
if not errorlevel 1 pause
goto :end

:done_fail
echo.
echo Der Build ist fehlgeschlagen ^(Exit-Code %RC%^).
echo Details stehen oben und in der Datei build-windows.log - bitte diese Datei schicken.
goto :pause_end

:no_dir
echo Konnte nicht in den Ordner der Batch-Datei wechseln: "%~dp0"
goto :pause_end

:no_ps1
echo tools\build-windows.ps1 fehlt. Bitte das KOMPLETTE Projekt entpacken
echo ^(die Datei nicht direkt aus dem ZIP heraus starten^).
>> "%LOG%" echo tools\build-windows.ps1 fehlt
goto :pause_end

:no_ps
echo PowerShell wurde nicht gefunden. Es wird Windows 10/11 oder Windows PowerShell 5.1 benoetigt.
>> "%LOG%" echo PowerShell nicht gefunden
goto :pause_end

:pause_end
rem Bei Fehlern immer warten, damit die Meldung nicht mit dem Fenster verschwindet.
if not defined NO_PAUSE pause
goto :end

:end
popd >nul 2>&1
endlocal & exit /b %RC%
