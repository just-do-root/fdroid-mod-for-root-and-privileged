# F-Droid (master) mit Installationsmethoden: Standard / Privileged Extension / Root

Stand: gepatcht auf F-Droid `master` (2.0.3). **Nicht kompiliert** (in der Entstehungsumgebung gab es kein Android SDK).
Der Code wurde sorgfältig gegen die vorhandenen Klassen geprüft, aber ein erster Build kann trotzdem eine
Fehlermeldung liefern. Schick sie mir einfach, dann behebe ich sie.

## Was geändert wurde

| Bereich | Datei |
|---|---|
| Einstellung "Installationsmethode" | `settings/SettingsConstants.kt`, `settings/SettingsManager.kt`, `ui/settings/Settings.kt`, `ui/settings/SettingsViewModel.kt`, `res/values*/strings.xml` (EN + DE) |
| Privileged Extension (Backport aus 1.23) | `install/PrivilegedInstaller.kt`, `aidl/.../IPrivilegedService.aidl`, `IPrivilegedCallback.aidl`, `<queries>` im Manifest |
| Root | `install/RootInstaller.kt` |
| Umschaltung beim Installieren | `install/AppInstallManager.kt` |
| Migrations-Hinweis ausgeblendet, wenn Extension gewählt | `utils/Utils.kt` |
| Neues Modul: Extension selbst bauen, vertraut deinem Schlüssel | `privileged-extension/` |
| Signing mit eigenem Schlüssel | `app/build.gradle.kts`, `keystore.properties.example` |
| Magisk-Modul packen | `tools/make_magisk_module.py`, `tools/magisk-module-template/` |

Verhalten: Ist die gewählte Methode nicht nutzbar (Extension fehlt, Root verweigert), fällt F-Droid beim Installieren
auf den Standard-Installer zurück. In den Einstellungen wird die Methode beim Auswählen sofort getestet
(Root: `su -c id` löst den Magisk-Dialog aus; Extension: wird gesucht und per AIDL geprüft). Schlägt der Test fehl,
springt die Einstellung zurück auf "Standard" und ein Hinweis erscheint.

## Warum ein eigenes Extension-Modul nötig ist

Die Extension erlaubt nur den Client `org.fdroid.fdroid` mit dem **offiziellen F-Droid-Zertifikat**. Ein selbst
gebauter F-Droid ist anders signiert und würde abgelehnt. Deshalb ist die Extension (v0.2.13, unverändert bis auf die
Whitelist) als Modul `privileged-extension` im Projekt. Beim Bauen liest sie dein Zertifikat aus
`keystore.properties` und nimmt es in die Whitelist auf. Das offizielle Zertifikat bleibt ebenfalls erlaubt.

## Bauen unter Windows

**Am einfachsten: `build-windows.bat` (siehe Abschnitt "Bauen unter Windows (Skript)" weiter unten).** Die folgenden Schritte sind der manuelle Weg.

1. **Android Studio** installieren (bringt JDK mit). Beim ersten Öffnen die **Android SDK Platform 37** installieren lassen.
2. Projektordner entpacken, in Android Studio **Open** wählen und den Sync abwarten.
3. **Eigenen Schlüssel erzeugen** (einmalig), in der Android-Studio-Konsole oder CMD im Projektordner:
   ```
   "C:\Program Files\Android\Android Studio\jbr\bin\keytool" -genkeypair -v -keystore my-fdroid.jks -alias fdroid -keyalg RSA -keysize 4096 -validity 36500
   ```
   Den Schlüssel gut sichern. Ohne ihn gibt es keine Updates.
4. `keystore.properties.example` nach `keystore.properties` kopieren und Passwörter eintragen.
5. Bauen:
   ```
   gradlew.bat :privileged-extension:assembleRelease :app:assembleFullDefaultRelease
   ```
   - F-Droid: `app\build\outputs\apk\fullDefault\release\`
   - Extension: `privileged-extension\build\outputs\apk\release\`
   
   Nimm die **full**-Variante (`org.fdroid.fdroid`). Die Basic-Variante (`org.fdroid.basic`) und Debug-Builds
   (`.debug`) werden von der Extension nicht akzeptiert.
6. Magisk-Modul packen (Python nötig):
   ```
   python tools\make_magisk_module.py
   ```
   Ergebnis: `fdroid-privileged-extension-own.zip`.

## Installieren

1. In Magisk **alte "F-Droid Privileged Extension"-Module deaktivieren/entfernen** (gleiche Paket-ID, würde kollidieren).
2. Das neue ZIP in Magisk (Module → Aus Speicher installieren) flashen und **neu starten**.
3. Offizielles F-Droid **deinstallieren** (gleiche Paket-ID, andere Signatur; deine installierten Apps bleiben) und die selbst
   gebaute, signierte F-Droid-APK installieren.
4. F-Droid → Einstellungen → **Installationsmethode** → "F-Droid Privileged Extension" oder "Root".

### KernelSU-Next ohne Metamodul (experimentell)

Nur für KernelSU-Next ohne automatische Mounts. Magisk braucht diese Schritte nicht.
Getestet mit KernelSU-Next 3.4.2 und Android 16 auf einem OnePlus 9 Pro. Der Hook-Modus bleibt
unverändert. Ein Fehler beim Einbinden der Systemdateien kann den Start verhindern. Vorher prüfen,
wie sich das Modul im KernelSU-Sicherheitsmodus oder über die Recovery deaktivieren lässt.
Für APK und Berechtigungsdatei stehen zusammen maximal 4 MiB im RAM bereit. Passen die Dateien
nicht hinein, bricht der Versuch vor dem Einbinden ab. Details stehen in `mount.log`.

1. Das ZIP in KernelSU-Next installieren und neu starten. Ohne `mode` bleibt der manuelle Mount aus.
   Alte Testmodule nicht aktivieren. Für jeden Schritt als root in den Modulordner wechseln:
   `cd /data/adb/modules/fdroid-privileged-extension-own`. Vor dem ersten Test prüfen, dass dort
   `post-mount.sh` und `mount-lib.sh` vorhanden sind, aber kein `post-fs-data.sh`.
2. `echo permissions > mode` ausführen und neu starten. `pm get-privapp-permissions org.fdroid.fdroid.privileged`
   muss `android.permission.INSTALL_PACKAGES` und `android.permission.DELETE_PACKAGES` enthalten.
   Andernfalls abbrechen und `mount.log` prüfen. Die APK ist in diesem Schritt noch nicht eingebunden.
3. Erst nach erfolgreicher Prüfung `echo full > mode` ausführen und neu starten.
   `pm path org.fdroid.fdroid.privileged` muss `/system/priv-app/F-DroidPrivilegedExtension/` enthalten.
   In F-Droid die Privileged Extension auswählen und die Diagnose ausführen.
4. Beide Tests gelten jeweils für **einen** Start. Erst wenn die Diagnose erfolgreich ist, mit
   `echo persistent > mode` den Mount für weitere Starts einschalten. Zum Abschalten `mode` entfernen
   oder das Modul deaktivieren und neu starten. Nach einem Modulupdate die Tests wiederholen.

**Rettung:** Nach einem fehlgeschlagenen einmaligen Test erneut starten. Bei dauerhaftem Modus
im Sicherheitsmodus das Modul deaktivieren oder in der Recovery mit zugänglichem `/data`
`touch /data/adb/modules/fdroid-privileged-extension-own/disable` ausführen und neu starten.

## Fehlersuche

- *"Privileged Extension ist nicht installiert"*: Modul nicht aktiv oder kein Neustart.
- *"hat keine Systemrechte oder vertraut der Signatur nicht"*: F-Droid wurde nicht mit demselben Schlüssel signiert
  wie die Extension, es ist die Basic-/Debug-Variante, oder die Rechte-Datei wurde nicht geladen.
- Logs: `adb logcat | findstr /i "PrivilegedService PrivilegedInstaller RootInstaller"`

## Bekannte Grenzen

- **Deinstallieren** läuft weiter über den normalen Systemdialog. Umgebaut wurde nur das Installieren.
- Root-Installation setzt F-Droid als Installer-Paket (`pm install -i`), dadurch klappen spätere Updates sauber.

## Bauen unter Ubuntu (Skript)

```
chmod +x build-ubuntu.sh
./build-ubuntu.sh
```

Das Skript installiert JDK 21 (apt), lädt die Android Command-line-Tools nach `~/Android/Sdk`, akzeptiert die Lizenzen,
erzeugt beim ersten Lauf einen eigenen Schlüssel (`my-fdroid.jks` + `keystore.properties`), baut Extension und F-Droid
und legt alles in `dist/` ab (APKs und das fertige Magisk-ZIP). Optionen: `--clean`, `SKIP_APT=1`.
Empfohlen: mindestens 8 GB RAM und etwa 10 GB freier Speicher. Das Skript verlangt standardmäßig mindestens 10 GB frei; mit `MIN_FREE_GB=<Zahl> ./build-ubuntu.sh` lässt sich das ändern.

## Android-TV-Version

Beide Build-Skripte (`build-ubuntu.sh`, `build-windows.bat`) bauen jetzt **zwei** F-Droid-APKs: die normale Android-Version und eine
Android-TV-Version. Mit `--no-tv` wird die TV-Version übersprungen.

- Ergebnis in `dist/`: `F-Droid-own-signed.apk` (Handy/Tablet) und `F-Droid-TV-own-signed.apk` (Fernseher).
- Technisch ist die TV-Version ein eigener Build-Typ `tv` (Gradle-Task `:app:assembleFullDefaultTv`, Ordner `app/src/tv`) mit
  `BuildConfig.TV_BUILD = true` und dem Versionsnamen-Zusatz `-tv`. Gleicher Code, gleicher Paketname, gleicher Schlüssel.
- Angepasst für TV: nur Querformat, Schrift 15 % größer, Rand von 48 dp links/rechts und 27 dp oben/unten (Overscan), Start über den
  TV-Launcher (`LEANBACK_LAUNCHER`) mit dem vorhandenen Banner. Bedienung mit der Fernbedienung (Steuerkreuz) läuft über die normale Compose-Fokussteuerung.
- Wegen des gleichen Paketnamens ersetzt die TV-APK die normale (und umgekehrt): pro Gerät nur eine der beiden installieren.
  Dafür passt die Privileged Extension auch zur TV-Version, ohne dass die Whitelist geändert werden muss.
- Installation auf dem Fernseher: Entwickleroptionen und Netzwerk-Debugging einschalten, dann
  `adb connect <IP>:5555` und `adb -s <IP>:5555 install -r dist/F-Droid-TV-own-signed.apk`.
- Hinweis: Die TV-Version habe ich nicht auf einem echten Fernseher ausprobiert. Die Skripte habe ich mit Attrappen getestet
  (beide APKs werden gefunden, mit deinem Schlüssel geprüft und nach `dist/` kopiert).

## Installationsmethoden: Stand jetzt

Standard, Privileged Extension, Root, **Shizuku**, **Dhizuku**, **microG** und **microG RE**. Ist die gewählte Methode beim Installieren
nicht nutzbar, fällt F-Droid auf den Standard-Installer zurück.

| Methode | Voraussetzung | Wie es funktioniert |
|---|---|---|
| Shizuku | Shizuku-App läuft (WLAN-ADB oder Root); beim Auswählen fragt Shizuku nach Zugriff für F-Droid | Der System-PackageInstaller wird mit dem Shizuku-Binder (shell/root) aufgerufen, wie im Shizuku-Installer von Aurora Store |
| Dhizuku | Dhizuku als Geräteadministrator eingerichtet; beim Auswählen fragt Dhizuku nach Zugriff | Der PackageInstaller wird mit dem Dhizuku-Binder aufgerufen, also als Device Owner. Als Installer wird das Dhizuku-Paket eingetragen |
| microG | microG Companion (`com.android.vending`, ab Version 84022620, mit `AppInstallActivity`) | Wie Aurora Store 4.8.4: Intent `org.microg.vending.action.INSTALL_PACKAGE` an microG, gestartet über eine unsichtbare Activity |
| microG RE | Ein microG-Installer: der microG Companion (`com.android.vending`) oder ein Companion, der mit demselben Schlüssel signiert ist wie dein installiertes microG RE (`app.revanced.android.gms`) | Derselbe Weg wie bei microG (Intent `org.microg.vending.action.INSTALL_PACKAGE`). Die Methode ist immer auswählbar. Fehlt der Installer, bleibt sie ausgewählt, F-Droid nimmt bis dahin den Standard-Installer und eine Meldung sagt, was fehlt |
| Andere Installer-App | Du trägst den Paketnamen ein (Vorgabe: `io.github.muntashirakon.AppManager`); die App muss APK-Dateien per "Öffnen mit" annehmen | F-Droid schickt die APK per `ACTION_VIEW` (APK-Mime-Typ, Content-URI) nur an dieses Paket und prüft danach, ob die App installiert wurde |

**microG:** microG meldet kein Ergebnis zurück. F-Droid prüft deshalb nach dem Schließen von microGs Installer, ob das Paket
wirklich neu installiert wurde. Ob dabei noch ein microG-Dialog erscheint, entscheidet microG selbst. Android kann das Starten
der Activity aus dem Hintergrund blockieren, dann F-Droid geöffnet lassen.

**microG RE:** Das GmsCore von microG RE (Morphe/ReVanced, `app.revanced.android.gms`) hat selbst **keinen** Installer. Ich habe das
Release-APK 7.4.0 geprüft: es enthält nur eine Selbst-Update-Funktion für microG RE. Der Installer steckt im microG Companion. Im
microG-RE-Quellcode ist er als Modul `vending-app` enthalten, in den Releases aber nicht. Für diese Methode brauchst du deshalb
zusätzlich den Companion, z. B. aus dem microG-F-Droid-Repo (`https://microg.org/fdroid/repo`) oder selbst gebaut. Der Installer wird nur
akzeptiert, wenn das Paket `com.android.vending` heißt (und neu genug ist) oder mit demselben Schlüssel wie dein microG RE signiert ist.
Andere Apps, die dieselbe Aktion anbieten, bekommen die APK nicht.

**Shizuku und Dhizuku** greifen per Reflection (mit `org.lsposed.hiddenapibypass`) auf versteckte Android-Schnittstellen zu.
Das ist bewusst ohne Stub-Module gelöst, kann aber bei einer neuen Android-Version brechen.

**Abhängigkeitsprüfung (`verification-metadata.xml`):** Die neuen Bibliotheken (Shizuku api/provider/aidl/shared, Dhizuku-API,
HiddenApiBypass) brauchen SHA-256-Einträge in `gradle/verification-metadata.xml`. Die trägt Gradle selbst ein:
`tools/sync-verification-metadata.sh` (Linux) bzw. unter Windows einmalig
```
gradlew.bat --write-verification-metadata sha256 :app:assembleFullDefaultRelease :privileged-extension:assembleRelease
```
`build-ubuntu.sh` ruft das automatisch auf, solange die Einträge fehlen. Die Hashes werden beim ersten Download berechnet
(Vertrauen beim ersten Mal). Prüfe danach `git diff gradle/verification-metadata.xml`, es sollten nur neue Komponenten dazukommen.

Logs: `adb logcat | findstr /i "PrivilegedService PrivilegedInstaller RootInstaller"`

## Bekannte Grenzen

- **Deinstallieren** läuft weiter über den normalen Systemdialog. Umgebaut wurde nur das Installieren.
- Root-Installation setzt F-Droid als Installer-Paket (`pm install -i`), dadurch klappen spätere Updates sauber.

## Bauen unter Ubuntu (Skript)

```
chmod +x build-ubuntu.sh
./build-ubuntu.sh
```

Das Skript installiert JDK 21 (apt), lädt die Android Command-line-Tools nach `~/Android/Sdk`, akzeptiert die Lizenzen,
erzeugt beim ersten Lauf einen eigenen Schlüssel (`my-fdroid.jks` + `keystore.properties`), baut Extension und F-Droid
und legt alles in `dist/` ab (APKs und das fertige Magisk-ZIP). Optionen: `--clean`, `SKIP_APT=1`.
Empfohlen: mindestens 8 GB RAM und etwa 10 GB freier Speicher. Das Skript verlangt standardmäßig mindestens 10 GB frei; mit `MIN_FREE_GB=<Zahl> ./build-ubuntu.sh` lässt sich das ändern.

## Installationsmethoden: Stand jetzt

Standard, Privileged Extension, Root, **Shizuku**, **Dhizuku**, **microG** und **microG RE**. Ist die gewählte Methode beim Installieren
nicht nutzbar, fällt F-Droid auf den Standard-Installer zurück.

| Methode | Voraussetzung | Wie es funktioniert |
|---|---|---|
| Shizuku | Shizuku-App läuft (WLAN-ADB oder Root); beim Auswählen fragt Shizuku nach Zugriff für F-Droid | Der System-PackageInstaller wird mit dem Shizuku-Binder (shell/root) aufgerufen, wie im Shizuku-Installer von Aurora Store |
| Dhizuku | Dhizuku als Geräteadministrator eingerichtet; beim Auswählen fragt Dhizuku nach Zugriff | Der PackageInstaller wird mit dem Dhizuku-Binder aufgerufen, also als Device Owner. Als Installer wird das Dhizuku-Paket eingetragen |
| microG | microG Companion (`com.android.vending`, ab Version 84022620, mit `AppInstallActivity`) | Wie Aurora Store 4.8.4: Intent `org.microg.vending.action.INSTALL_PACKAGE` an microG, gestartet über eine unsichtbare Activity |
| microG RE | Ein microG-Installer: der microG Companion (`com.android.vending`) oder ein Companion, der mit demselben Schlüssel signiert ist wie dein installiertes microG RE (`app.revanced.android.gms`) | Derselbe Weg wie bei microG (Intent `org.microg.vending.action.INSTALL_PACKAGE`). Die Methode ist immer auswählbar. Fehlt der Installer, bleibt sie ausgewählt, F-Droid nimmt bis dahin den Standard-Installer und eine Meldung sagt, was fehlt |

**microG:** microG meldet kein Ergebnis zurück. F-Droid prüft deshalb nach dem Schließen von microGs Installer, ob das Paket
wirklich neu installiert wurde. Ob dabei noch ein microG-Dialog erscheint, entscheidet microG selbst. Android kann das Starten
der Activity aus dem Hintergrund blockieren, dann F-Droid geöffnet lassen.

**Shizuku und Dhizuku** greifen per Reflection (mit `org.lsposed.hiddenapibypass`) auf versteckte Android-Schnittstellen zu.
Das ist bewusst ohne Stub-Module gelöst, kann aber bei einer neuen Android-Version brechen.

**Abhängigkeitsprüfung:** Die neuen Bibliotheken (Shizuku, Dhizuku, HiddenApiBypass) stehen nicht in
`gradle/verification-metadata.xml`. `build-ubuntu.sh` schaltet die Prüfung ab. Unter Windows an jeden `gradlew.bat`-Aufruf
`--dependency-verification=off` anhängen.

Logs: `adb logcat | grep -i "BinderWrapperInstaller\|ShizukuInstaller\|DhizukuInstaller\|MicroGInstaller"`

**Andere Installer-App:** Das Textfeld für den Paketnamen erscheint, sobald die Methode gewählt ist. Beim Auswählen und bei
jeder Änderung des Namens prüft F-Droid, ob die App installiert ist und APK-Dateien annimmt. Ist das nicht so, wird bis zur
Korrektur der Standard-Installer verwendet (die Auswahl bleibt bestehen, damit du den Namen korrigieren kannst). Wie bei microG
gibt es kein Ergebnis von der anderen App: F-Droid wartet bis zu 5 Minuten, ob das Paket neu installiert wird. Bricht du dort
ab, endet das erst nach dieser Zeit mit einer Fehlermeldung.

## Übersetzungen der neuen Optionen

Alle Texte der Installationsmethoden und des Feldes "Paketname der Installer-App" (37 Strings) sind in 82 Sprachordnern
vorhanden. Android wählt automatisch nach der Systemsprache: deutsches Android zeigt Deutsch, russisches Russisch usw.

- Sehr gut abgedeckt (hohe Sicherheit): Deutsch, Englisch, Französisch, Spanisch, Italienisch, Portugiesisch (PT/BR), Russisch,
  Ukrainisch, Polnisch, Niederländisch, Türkisch, Japanisch, Koreanisch, Chinesisch (vereinfacht/traditionell), Arabisch,
  Tschechisch, Schwedisch, Dänisch, Finnisch, Norwegisch, Ungarisch, Rumänisch, Griechisch, Bulgarisch u. a. große Sprachen.
- Kleinere Sprachen (z. B. Armenisch, Georgisch, Kasachisch, Mongolisch, Singhalesisch, Telugu, Luxemburgisch, Asturisch,
  Okzitanisch, Walisisch, Irisch, Esperanto) sind sorgfältig übersetzt, sollten aber von Muttersprachlern gegengelesen werden.
- **Nicht übersetzt** (fallen automatisch auf Englisch zurück): Berberisch (ber, tzm), Tibetisch, Bretonisch, Brahui, Sorani (ckb),
  Schottisch-Gälisch, Kabylisch, Kurmandschi, Birmanisch, Nahuatl, Odia, Pashto, Pandschabi (Pakistan), Sardisch, Shona, Somali,
  Toki Pona, Tatarisch, Uigurisch. Hier wollte ich lieber Englisch als schlechte Übersetzungen.

Die Übersetzungen liegen als Textdatei in `tools/i18n/install_method_translations.txt` (je Sprache 32 Zeilen).
Zum Korrigieren oder Ergänzen einer Sprache: Block anpassen bzw. anhängen und
`python3 tools/apply_install_method_translations.py` ausführen (überschreibt vorhandene Einträge nicht; zum Ändern eines
bereits eingetragenen Textes die Zeile direkt in `app/src/main/res/values-xx/strings.xml` ändern).

## Stabilität und Prüfungen

**Build-Skript (`build-ubuntu.sh`)**
- Schreibt alles in `build-ubuntu.log` (bei Problemen diese Datei schicken).
- Vorabprüfungen: freier Speicher, RAM, Internet. Gradle bekommt automatisch eine passende Heap-Größe.
- `apt` läuft nur noch, wenn wirklich etwas fehlt. Downloads und Gradle werden bei Netzfehlern wiederholt.
- Prüft am Ende, dass F-Droid **und** die Extension mit deinem Schlüssel signiert sind. Sonst lehnt die Extension F-Droid ab.
- Bricht der Sync der Verification-Metadaten ab, wird die ursprüngliche Datei wiederhergestellt.

**App**
- Wirft eine Installationsmethode unerwartet eine Exception, stürzt F-Droid nicht ab, sondern nutzt den Standard-Installer.
- Release-Build (R8): Regeln für Shizuku, Dhizuku und HiddenApiBypass ergänzt.

**Extension (`privileged-extension/CHANGES.md`)**: Drei echte Fehler der Originalversion behoben (Callback zu spät gesetzt,
Abstürze und fehlende Rückmeldung bei Fehlern, falscher Standard-Statuscode, der "Erfolg" bedeutete).

**Tests und Prüfungen**
- Unit-Tests: `./gradlew :app:testFullDefaultDebugUnitTest` (u. a. Einstellung der Installationsmethode, Paketnamen-Prüfung).
- Übersetzungen: `python3 tools/check_translations.py` (Vollständigkeit, Escapes, unveränderte Produktnamen).
- GitHub Actions (`.github/workflows/build.yml`): baut und testet bei jedem Push mit echtem Android SDK und lädt die
  Debug-APKs als Artefakt hoch. Über "Run workflow" erzeugt der zweite Job eine fertige `verification-metadata.xml`.
  Die Debug-APKs sind nur zum Prüfen, dass alles kompiliert. Installieren solltest du den Build aus `build-ubuntu.sh`.

## Root: ohne jede Bestätigung

Mit der Installationsmethode **Root** braucht F-Droid jetzt auch an den übrigen Stellen keine Bestätigung mehr:

- **Installieren und Updaten** von Apps: wie bisher per `pm install`, ohne Dialog.
- **Deinstallieren**: Der Menüeintrag "Deinstallieren" nutzt `pm uninstall` mit Root statt des System-Dialogs. Klappt das nicht
  (Root verweigert oder `pm` meldet einen Fehler), erscheint wie früher der normale Dialog.
- **Update von F-Droid selbst**: Android beendet F-Droid mitten im Vorgang. Die Root-Shell startet F-Droid danach automatisch neu.
- Die Benachrichtigung "Updates brauchen manuelle Aktion" (Berechtigung "Unbekannte Apps installieren") erscheint nur noch mit
  der Standard-Methode. Mit allen anderen Methoden wird diese Berechtigung nicht gebraucht.
- Installiert und deinstalliert wird für den Benutzer, unter dem F-Droid läuft (normal Benutzer 0, in Zweitprofilen der passende).
- Paketnamen gehen in ein Root-Kommando und werden vorher streng geprüft (nur Buchstaben, Ziffern, `_` und Punkte).

Hinweis: Die stille Deinstallation gibt es bewusst nur für Root. Für Shizuku, Dhizuku und die Extension kann ich sie bei Bedarf ergänzen.

## Bauen unter Windows (Skript)

Doppelklick auf `build-windows.bat` im Projektordner, oder in der Eingabeaufforderung: `build-windows.bat`.

- Voraussetzung: Windows 10/11 mit Internet. Ein JDK 17 oder neuer wird automatisch gefunden (`JAVA_HOME`, Android Studio,
  Temurin, Microsoft, Zulu, ...). Fehlt eins: `winget install EclipseAdoptium.Temurin.21.JDK`.
- Das Skript lädt bei Bedarf die Android Command-line-Tools nach `%LOCALAPPDATA%\Android\Sdk`, akzeptiert die Lizenzen,
  erzeugt beim ersten Lauf deinen Schlüssel, synchronisiert die Verification-Metadaten, baut Extension und F-Droid und legt alles
  in `dist\` ab (mit Magisk-ZIP, dafür wird kein Python gebraucht). Zum Schluss prüft es, dass beide APKs mit deinem Schlüssel
  signiert sind.
- Optionen: `build-windows.bat --clean` und `--no-sync`. Mindest-Speicher ändern: vorher `set MIN_FREE_GB=5`.
  Optional kann der Download der Command-line-Tools gegen eine SHA-256 geprüft werden: `set CMDLINE_TOOLS_SHA256=<hex>`.
- Sicherheit: Das Passwort des Schlüssels wird nicht auf der Kommandozeile übergeben (nur per Umgebungsvariable), und
  `my-fdroid.jks` sowie `keystore.properties` sind nur für deinen Benutzer lesbar.
- Das Log liegt in `build-windows.log` (bei Fehlern bitte diese Datei schicken). Schon die Batch-Datei schreibt dort hinein
  (Projektordner, gefundene PowerShell, Exit-Code), so sieht man auch, wenn PowerShell gar nicht erst startet.
- Das Fenster bleibt bei jedem Fehler offen (`pause`), bei Doppelklick auch am Ende. Ohne Warten (z. B. in Skripten): vorher `set NO_PAUSE=1`.
- Wenn sich beim Start scheinbar nichts tut:
  - Den Ordner **ganz entpacken** und die Datei nicht direkt aus dem ZIP heraus starten (sonst fehlt `tools\build-windows.ps1`).
  - Bei der Meldung "Der Computer wurde durch Windows geschützt" (SmartScreen): *Weitere Informationen*, dann *Trotzdem ausführen*.
    Alternativ vorher Rechtsklick auf die ZIP-Datei, *Eigenschaften*, *Zulassen*, dann erst entpacken.
  - Einen **kurzen Ordnerpfad** wählen (z. B. `C:\fdroid`), Windows hat ein Pfadlimit von 260 Zeichen.
  - Ist `build-windows.log` leer oder fehlt sie, lief die Batch-Datei nicht: dann bitte einen Screenshot des Fensters schicken.
- Technik: `build-windows.bat` startet nur `tools\build-windows.ps1` (PowerShell ist auf Windows vorinstalliert). Das Magisk-ZIP
  macht `tools\make_magisk_module.ps1` (Pfade im ZIP mit `/`, Skripte mit Unix-Zeilenenden). `.gitattributes` sorgt dafür, dass
  Git unter Windows die Zeilenenden nicht zerstört.
- Hinweis: Ich konnte die Dateien nicht auf einem echten Windows ausführen. Die Logik von `tools\build-windows.ps1` habe ich mit
  PowerShell 7 unter Linux getestet, auch den kompletten Ablauf mit Attrappen für SDK, Gradle und apksigner (Erfolg, zweiter Lauf mit
  vorhandenem Schlüssel, unbekannte Option, nicht beschreibbares Log, Gradle-Fehler). `build-windows.bat` selbst konnte ich nur
  zeilenweise prüfen, nicht in einer echten `cmd.exe` ausführen.

## Privileged Extension: Diagnose und mehr Zuverlässigkeit

**Diagnose:** Ist die Methode "F-Droid Privileged Extension" gewählt, gibt es in den Einstellungen den Eintrag
"Privileged-Extension-Diagnose". Der Dialog zeigt (Text zum Kopieren): Paketname und Signatur-SHA-256 von F-Droid, ob die Extension
installiert und aktiv ist, wo sie liegt (priv-app?), ob sie `INSTALL_PACKAGES`/`DELETE_PACKAGES` hat, ob die Verbindung klappt, ob sie
F-Droid akzeptiert, und was zu tun ist.

**Genaue Fehlerursachen** statt einer vagen Meldung (jeweils mit Hinweis, dass der Standard-Installer verwendet wird):
nicht installiert, deaktiviert, keine Systemrechte (nicht als priv-app mit Rechte-Datei), oder die Extension lehnt diese App ab
(Paketname/Signatur), oder keine Verbindung. Die Meldung erscheint einmal pro Ursache. Die Auswahl der Methode bleibt dabei bestehen,
damit die Diagnose erreichbar bleibt (früher wurde sie auf "Standard" zurückgesetzt).

**Robuster:**
- Pro Installation nur noch eine Verbindung, beim Start der Extension (nach einem Neustart oft langsam) 30 s Zeit und ein zweiter Versuch.
- Stürzt der Extension-Prozess mitten in der Installation ab, wird das erkannt (vorher bis zu 5 Minuten Warten).
- Geht nur die Rückmeldung verloren, die App wurde aber installiert, zählt das als Erfolg.
- Stille **Deinstallation** auch über die Extension (wie bei Root; bei Problemen erscheint der normale Dialog).
- Extension selbst: drei Fehler des Originals behoben, siehe `privileged-extension/CHANGES.md`. Außerdem wird F-Droid
  "basic" (`org.fdroid.basic`) mit deinem Schlüssel akzeptiert, nicht nur `org.fdroid.fdroid`.

**Typische Ursachen, wenn es nicht geht** (die Diagnose sagt dir, welche):
1. Es ist noch die offizielle Extension aus einem alten Magisk-Modul installiert. Die vertraut nur dem offiziellen F-Droid-Zertifikat.
   Lösung: altes Modul entfernen, das ZIP aus `dist\` flashen, neu starten.
2. Es wurde ein Debug- oder Basic-Build benutzt. Nimm den Release-Build "full" aus dem Build-Skript.
3. Nach dem Flashen wurde nicht neu gestartet.
