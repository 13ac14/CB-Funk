@echo off
REM Einmalig: Admin-Schluessel erzeugen und danach das Setup bauen
cd /d "%~dp0\.."
call dart run tools\admin_key.dart || goto :ende
echo.
echo Jetzt wird das Setup mit dem neuen Schluessel gebaut (einige Minuten) ...
call installer\build_installer.bat || goto :ende
echo.
echo Alles fertig. Das Setup liegt in installer\Output
:ende
pause
