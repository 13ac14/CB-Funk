@echo off
REM Lokaler Build der Android-App (Flutter und Android SDK muessen installiert sein)
REM Ergebnis: installer\Output\CB-Funk-<Version>.apk (+ .sha256)
REM Signiert mit secrets\android-key.properties / secrets\android-release.jks
REM (nie im Git, gut aufheben: ohne diesen Schluessel lassen sich installierte
REM Apps nicht mehr aktualisieren). Fehlt er, wird mit dem Debug-Schluessel signiert.
cd /d "%~dp0\.."
REM Gradle-Zwischenspeicher (mehrere GB) nach D:, falls das SDK dort liegt (C: ist knapp)
if not defined GRADLE_USER_HOME if exist D:\Android\Sdk set GRADLE_USER_HOME=D:\Android\gradle
call flutter pub get || exit /b 1
if not exist secrets\cb2_key.json (
  echo FEHLT: secrets\cb2_key.json - ohne ihn kann CB 2 die Serverdaten nicht lesen
  exit /b 1
)
if not exist secrets\android-key.properties echo HINWEIS: kein Release-Schluessel, APK wird mit dem Debug-Schluessel signiert
call flutter build apk --release --dart-define-from-file=secrets\cb2_key.json || exit /b 1

for /f "usebackq delims=" %%v in (`powershell -NoProfile -Command "(Select-String -Path pubspec.yaml -Pattern '^version:\s*([0-9.]+)').Matches[0].Groups[1].Value"`) do set APPVER=%%v
if not exist installer\Output mkdir installer\Output
copy /Y build\app\outputs\flutter-apk\app-release.apk installer\Output\CB-Funk-%APPVER%.apk || exit /b 1
powershell -NoProfile -Command "$h = (Get-FileHash 'installer\Output\CB-Funk-%APPVER%.apk' -Algorithm SHA256).Hash; Set-Content -Encoding ascii 'installer\Output\CB-Funk-%APPVER%.apk.sha256' ($h + ' *CB-Funk-%APPVER%.apk'); Write-Host ('SHA-256: ' + $h)" || exit /b 1
echo Fertig: installer\Output\CB-Funk-%APPVER%.apk
