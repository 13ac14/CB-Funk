@echo off
REM Lokaler Build des Windows-Installers (Flutter und Inno Setup 6 muessen installiert sein)
REM Ergebnis: installer\Output\CB-Funk-Setup-<Version>.exe und CB-Funk-<Version>-portable.zip
cd /d "%~dp0\.."
if not exist windows\runner (
  flutter create --platforms=android,windows --project-name cb_funk --org de.cbfunk .
)
copy /Y assets\icons\app_icon.ico windows\runner\resources\app_icon.ico
call flutter pub get || exit /b 1
REM Zello-Zugang (Issuer + Private Key) nur lokal aus secrets\zello.json, nie im Git
set ZELLO_DEFINES=
if exist secrets\zello.json set ZELLO_DEFINES=--dart-define-from-file=secrets\zello.json
REM CB 2: Serverdaten sind NICHT im Programm, der Admin veroeffentlicht sie ueber CB 1.
REM Nur der Schluessel zum Entschluesseln kommt aus secrets\cb2_key.json (nie im Git, gut
REM aufheben: mit einem neuen Schluessel koennen aeltere Programme neue Daten nicht lesen).
if not exist secrets mkdir secrets
if not exist secrets\cb2_key.json (
  echo Neuer Schluessel fuer CB 2: secrets\cb2_key.json
  powershell -NoProfile -Command "$b = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b); Set-Content -Encoding ascii 'secrets\cb2_key.json' ('{' + [char]34 + 'CB2_KEY' + [char]34 + ':' + [char]34 + [Convert]::ToBase64String($b) + [char]34 + '}')" || exit /b 1
)
call flutter build windows --release %ZELLO_DEFINES% --dart-define-from-file=secrets\cb2_key.json || exit /b 1

REM Version aus pubspec.yaml lesen (z. B. "version: 1.3.0+30" -> 1.3.0)
for /f "usebackq delims=" %%v in (`powershell -NoProfile -Command "(Select-String -Path pubspec.yaml -Pattern '^version:\s*([0-9.]+)').Matches[0].Groups[1].Value"`) do set APPVER=%%v
echo Version: %APPVER%

"%ProgramFiles(x86)%\Inno Setup 6\ISCC.exe" /DAppVersion=%APPVER% installer\cbfunk.iss || exit /b 1
REM Ohne den Ordner tools (Zadig), wie im Setup
powershell -NoProfile -Command "Get-ChildItem 'build\windows\x64\runner\Release' -Exclude tools | Compress-Archive -DestinationPath 'installer\Output\CB-Funk-%APPVER%-portable.zip' -Force" || exit /b 1
REM Pruefsumme zum Vergleichen auf anderen PCs
powershell -NoProfile -Command "$h = (Get-FileHash 'installer\Output\CB-Funk-Setup-%APPVER%.exe' -Algorithm SHA256).Hash; Set-Content -Encoding ascii 'installer\Output\CB-Funk-Setup-%APPVER%.exe.sha256' ($h + ' *CB-Funk-Setup-%APPVER%.exe'); Write-Host ('SHA-256: ' + $h)" || exit /b 1
echo Fertig: installer\Output\
