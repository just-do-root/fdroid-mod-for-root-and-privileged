# Sicherheits-Härtung (Root-Installer, Privileged Extension, Downloads)

## Installationswege
- **Root** (`RootInstaller`): APK wird einmal geöffnet und exakt so viele Bytes in die Root-Shell gestreamt.
  Dort: `uid 0` prüfen, privates `0700`-Verzeichnis (`mktemp -d`, `umask 077`), Datei `0400`, Größe und
  SHA-256 gegen den Repo-Index prüfen, Datei öffnen + löschen, dann `cat <&3 | pm install -S`.
  Kein Pfad außerhalb des Root-Verzeichnisses, keine unverifizierten Fallbacks, alle Shell-Parameter validiert.
- **Privileged Extension**: neue AIDL-Methode `installPackageVerified` (ab Extension-Version 2140), die Extension
  hasht exakt die Bytes der Install-Session. Ältere Extension: privater, beim Kopieren gehashter Zwischenstand.
- **Shizuku/Dhizuku**: Kopieren und Hashen in einem Durchlauf, Abbruch vor `commit` bei Abweichung.
- **microG / microG RE / Externer Installer**: Hash-Prüfung direkt vor der Übergabe. Bei „microG RE“ bekommt nur
  `com.android.vending` (neu genug) oder ein mit demselben Schlüssel wie das installierte microG RE signiertes Paket die APK.

## Privileged Extension (Dienst)
- Aufrufer: genau ein Paket pro UID, Zertifikat in konstanter Zeit verglichen, jeder Fehler = Zugriff verweigert.
- Whitelist: mit eigenem Schlüssel (`keystore.properties`) wird **nur** dieser Schlüssel vertraut.
- URIs: nur `content://<aufrufer>.fileprovider/...`, die der Aufrufer selbst lesen darf (kein `file:`).
- `getInstalledPackages` nur für erlaubte Aufrufer, `deletePackage` validiert den Paketnamen.

## Downloads / Eingaben
- Hash aus dem Index wird vor Verwendung als Dateiname validiert (`^[0-9a-f]{64}$`).
- Datei mit falschem Hash wird sofort gelöscht, mehr Daten als angekündigt brechen den Download ab.
- Links aus Repo-Metadaten: nur `http`, `https`, `mailto`, `bitcoin`, `litecoin`.
- Keine vollständigen Intent-URIs mehr im Log (können Zugangsdaten enthalten).

## Build
- `build-ubuntu.sh`: Keystore-Passwort nicht auf der Kommandozeile, Schlüsseldatei `0600`, SDK-Download nur
  per HTTPS (optional `CMDLINE_TOOLS_SHA256`).

- `build-windows.bat` / `tools/build-windows.ps1`: PowerShell mit vollem Pfad, Fenster bleibt bei Fehlern offen,
  Keystore-Passwort per Umgebungsvariable (nicht auf der Kommandozeile), Schlüsseldateien nur für den Benutzer lesbar
  (`icacls`), optionale SHA-256-Prüfung der Command-line-Tools (`CMDLINE_TOOLS_SHA256`).

- Android-TV-Version: eigener Build-Typ `tv` (gleicher Schlüssel, gleicher Paketname). Beide Build-Skripte prüfen auch die TV-APK
  gegen deinen Schlüssel, bevor sie nach `dist/` kommt.

## Prüfen
- `./gradlew test` (u. a. `RootInstallerTest`: Skript-Aufbau, Injection-Abwehr, Hashing).
- Root-Skript wurde mit dem echten Kotlin-Code erzeugt und gegen manipulierte/gekürzte/verlängerte APKs,
  falschen Hash, Nicht-Root und falsche Verzeichnisrechte getestet.
