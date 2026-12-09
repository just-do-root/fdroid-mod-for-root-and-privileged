#!/usr/bin/env bash
# Baut F-Droid (gepatcht, normale Android-Version UND Android-TV-Version) + Privileged Extension
# + Magisk-Modul auf Ubuntu.
#
# Benutzung:   ./build-ubuntu.sh               alles: Abhängigkeiten, SDK, Schlüssel, Build, Magisk-ZIP
#              ./build-ubuntu.sh --clean       vorher "gradlew clean"
#              ./build-ubuntu.sh --no-sync     Verification-Metadaten nicht synchronisieren
#              ./build-ubuntu.sh --no-tv       Android-TV-Version nicht bauen (spart Zeit)
#              FORCE_APT=1 ./build-ubuntu.sh   apt-Schritt erzwingen (sonst nur wenn etwas fehlt)
#              SKIP_NET_CHECK=1 ...            Internet-Vorabprüfung überspringen (z. B. hinter Proxy)
#              MIN_FREE_GB=5 ...               Mindest-Speicher ändern (Standard: 10 GB)
#              CMDLINE_TOOLS_SHA256=<hex> ...  SDK-Download gegen diese SHA-256 prüfen (optional)
# Ergebnis:    ./dist/  (F-Droid APK, F-Droid-TV APK, Extension APK, Magisk-ZIP)
# Log:         ./build-ubuntu.log  (bei Fehlern bitte diese Datei schicken)
set -Eeuo pipefail

cd "$(dirname "$(readlink -f "$0")")"
PROJECT_DIR="$PWD"
LOG_FILE="$PROJECT_DIR/build-ubuntu.log"
: > "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}"
# Version der Android Command-line-Tools. Bei Download-Fehler wird eine ältere probiert.
CMDLINE_TOOLS_VERSIONS=("${CMDLINE_TOOLS_VERSION:-13114758}" "11076708")
JDK_PACKAGE="${JDK_PACKAGE:-openjdk-21-jdk-headless}"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mHinweis: %s\033[0m\n' "$*" >&2; }
die()  { printf '\n\033[1;31mFehler: %s\033[0m\n' "$*" >&2; exit 1; }
trap 'rc=$?; printf "\n\033[1;31mAbbruch in Zeile %s (Exit-Code %s). Details in %s\033[0m\n" "$LINENO" "$rc" "$LOG_FILE" >&2' ERR

retry() { # retry <versuche> <befehl...>
  local max=$1 i=1; shift
  until "$@"; do
    [ "$i" -lt "$max" ] || return 1
    warn "Versuch $i/$max fehlgeschlagen, neuer Versuch in 10 s ..."
    i=$((i + 1)); sleep 10
  done
}

# Legt einen Ordner an und räumt dabei Hindernisse auf dem Weg weg: Ein kaputter Symlink (zeigt ins Leere)
# oder eine Datei an der Stelle eines Ordners wird nicht gelöscht, sondern umbenannt (*.kaputt.<Zeit>).
# Hintergrund: "mkdir -p" meldet dann nur "Already exists" (Rust-coreutils) bzw. "File exists" (GNU).
ensure_dir() {
  local target="$1" part="" comp
  local -a parts
  mkdir -p "$target" 2>/dev/null && return 0
  warn "Konnte $target nicht anlegen, suche die Ursache ..."
  IFS=/ read -r -a parts <<< "${target#/}"
  for comp in "${parts[@]}"; do
    [ -n "$comp" ] || continue
    part="$part/$comp"
    if [ -L "$part" ] && [ ! -e "$part" ]; then
      warn "Kaputter Symlink (zeigt ins Leere): $part -> $(readlink "$part"). Benenne um nach $part.kaputt.$$"
      mv -- "$part" "$part.kaputt.$$" || return 1
    elif [ -e "$part" ] && [ ! -d "$part" ]; then
      warn "$part ist eine Datei, kein Ordner. Benenne um nach $part.kaputt.$$"
      mv -- "$part" "$part.kaputt.$$" || return 1
    fi
  done
  mkdir -p "$target" 2>/dev/null
}

# Zeigt, wie der Pfad aussieht (für die Fehlersuche).
describe_path() {
  local target="$1" part="" comp
  local -a parts
  IFS=/ read -r -a parts <<< "${target#/}"
  for comp in "${parts[@]}"; do
    [ -n "$comp" ] || continue
    part="$part/$comp"
    { ls -ld -- "$part" 2>&1 | sed 's/^/    /' >&2; } || true
  done
}

# Hauptversion von Java. Die Ausgabe von "java -version" kann mit Hinweiszeilen beginnen
# (z. B. "Picked up JAVA_TOOL_OPTIONS: ..."), deshalb wird nach der Zeile mit "version" gesucht.
java_major() {
  java -version 2>&1 | grep -m1 'version "' | sed 's/.*version "\([0-9]*\)\(\.\([0-9]*\)\)\{0,1\}.*/\1 \3/' \
    | awk '{ if ($1 == 1 && $2 != "") print $2; else print $1 }'
}

DO_CLEAN=0
DO_SYNC=1
DO_TV=1
for arg in "$@"; do
  case "$arg" in
    --clean) DO_CLEAN=1 ;;
    --no-sync) DO_SYNC=0 ;;
    --no-tv) DO_TV=0 ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) die "Unbekannte Option: $arg" ;;
  esac
done
[ "${SKIP_SYNC:-0}" != "1" ] || DO_SYNC=0

[ "$(id -u)" -ne 0 ] || die "Bitte NICHT als root starten (das SDK landet sonst in /root). Das Skript nutzt sudo selbst, wo nötig."

# ---------------------------------------------------------------- 0. Vorabprüfungen
log "Prüfe System"
FREE_GB="$(df -Pk "$PROJECT_DIR" | awk 'NR==2 {print int($4/1048576)}')"
MEM_GB="$(awk '/MemTotal/ {print int($2/1048576)}' /proc/meminfo)"
echo "Freier Speicher: ${FREE_GB} GB, RAM: ${MEM_GB} GB"
MIN_FREE_GB="${MIN_FREE_GB:-10}"
[ "${FREE_GB:-0}" -ge "$MIN_FREE_GB" ] || die "Zu wenig freier Speicherplatz (${FREE_GB} GB). Es werden mindestens ${MIN_FREE_GB} GB gebraucht (zum Ändern: MIN_FREE_GB=<Zahl> ./build-ubuntu.sh)."
[ "${MEM_GB:-0}" -ge 6 ] || warn "Nur ${MEM_GB} GB RAM. Der Build kann scheitern oder sehr langsam sein. Empfohlen: mindestens 8 GB."

# Heap für Gradle: 60 % des RAMs, zwischen 3 und 8 GB
XMX=$(( MEM_GB * 6 / 10 )); [ "$XMX" -le 8 ] || XMX=8; [ "$XMX" -ge 3 ] || XMX=3
export GRADLE_JVMARGS="-Xmx${XMX}g -XX:MaxMetaspaceSize=1g -Dfile.encoding=UTF-8"

# ---------------------------------------------------------------- 1. Pakete (nur wenn etwas fehlt)
need_apt=0
for c in javac keytool curl unzip python3; do command -v "$c" >/dev/null 2>&1 || need_apt=1; done
if command -v java >/dev/null 2>&1; then
  [ "$(java_major)" -ge 17 ] 2>/dev/null || need_apt=1
fi
if [ "$need_apt" = 1 ] || [ "${FORCE_APT:-0}" = 1 ]; then
  log "Installiere Abhängigkeiten (apt, sudo-Passwort wird evtl. abgefragt)"
  sudo apt-get update
  sudo apt-get install -y "$JDK_PACKAGE" curl unzip python3 ca-certificates
else
  log "Benötigte Programme sind schon installiert, überspringe apt"
fi

# ---------------------------------------------------------------- 2. Java
if [ -z "${JAVA_HOME:-}" ]; then
  JAVAC_PATH="$(readlink -f "$(command -v javac || true)" 2>/dev/null || true)"
  [ -n "$JAVAC_PATH" ] || die "javac nicht gefunden. Installiere ein JDK (apt install $JDK_PACKAGE)."
  JAVA_HOME="$(dirname "$(dirname "$JAVAC_PATH")")"
fi
export JAVA_HOME
export PATH="$JAVA_HOME/bin:$PATH"
JAVA_MAJOR="$(java_major)"
[ "${JAVA_MAJOR:-0}" -ge 17 ] || die "JDK 17 oder neuer nötig (gefunden: ${JAVA_MAJOR:-unbekannt})."
command -v keytool >/dev/null || die "keytool fehlt (gehört zum JDK)."
log "Java $JAVA_MAJOR ($JAVA_HOME)"

# ---------------------------------------------------------------- 2b. Internet
if [ "${SKIP_NET_CHECK:-0}" != "1" ]; then
  log "Prüfe Internetverbindung"
  for host in dl.google.com repo.maven.apache.org services.gradle.org; do
    curl -fsSI --max-time 20 "https://$host" >/dev/null 2>&1 \
      || die "Keine Verbindung zu $host. Internet/Proxy prüfen (oder SKIP_NET_CHECK=1 setzen, wenn alles schon im Cache liegt)."
  done
fi

# ---------------------------------------------------------------- 3. Android SDK
export ANDROID_HOME="$ANDROID_SDK_ROOT"
export ANDROID_SDK_ROOT
SDKMANAGER="$ANDROID_SDK_ROOT/cmdline-tools/latest/bin/sdkmanager"

# sdkmanager ist da, aber nicht ausführbar (z. B. von einem Laufwerk ohne Rechte)? Dann reicht chmod.
[ ! -f "$SDKMANAGER" ] || [ -x "$SDKMANAGER" ] || chmod u+x "$SDKMANAGER" "$(dirname "$SDKMANAGER")"/* 2>/dev/null || true

if [ ! -x "$SDKMANAGER" ]; then
  log "Lade Android Command-line-Tools"
  if ! ensure_dir "$ANDROID_SDK_ROOT/cmdline-tools"; then
    warn "Der SDK-Ordner $ANDROID_SDK_ROOT ist nicht benutzbar. So sieht der Pfad aus:"
    describe_path "$ANDROID_SDK_ROOT/cmdline-tools"
    FALLBACK_SDK="${XDG_DATA_HOME:-$HOME/.local/share}/fdroid-build/android-sdk"
    warn "Weiche auf $FALLBACK_SDK aus (das SDK wird dort neu geladen)."
    ANDROID_SDK_ROOT="$FALLBACK_SDK"
    export ANDROID_HOME="$ANDROID_SDK_ROOT" ANDROID_SDK_ROOT
    SDKMANAGER="$ANDROID_SDK_ROOT/cmdline-tools/latest/bin/sdkmanager"
    ensure_dir "$ANDROID_SDK_ROOT/cmdline-tools" || { describe_path "$ANDROID_SDK_ROOT/cmdline-tools"; die "Auch der Ausweichordner $ANDROID_SDK_ROOT lässt sich nicht anlegen (siehe oben). Setze ANDROID_SDK_ROOT=<beschreibbarer Ordner>."; }
  fi
  TMP_ZIP="$(mktemp --suffix=.zip)"
  ok=0
  for v in "${CMDLINE_TOOLS_VERSIONS[@]}"; do
    url="https://dl.google.com/android/repository/commandlinetools-linux-${v}_latest.zip"
    echo "Versuche $url"
    if retry 3 curl -fL --proto '=https' --tlsv1.2 -o "$TMP_ZIP" "$url" && unzip -tq "$TMP_ZIP" >/dev/null 2>&1; then
      # Optional: erwartete SHA-256 der ZIP (steht auf der Google-Downloadseite) erzwingen
      if [ -n "${CMDLINE_TOOLS_SHA256:-}" ] && [ "$(sha256sum "$TMP_ZIP" | cut -d' ' -f1)" != "${CMDLINE_TOOLS_SHA256,,}" ]; then
        warn "SHA-256 der Command-line-Tools passt nicht zu CMDLINE_TOOLS_SHA256, verwerfe Download."
        continue
      fi
      ok=1; break
    fi
  done
  [ "$ok" = 1 ] || die "Download der Command-line-Tools fehlgeschlagen. Setze CMDLINE_TOOLS_VERSION=<Nummer> (siehe https://developer.android.com/studio#command-line-tools-only)."
  rm -rf "$ANDROID_SDK_ROOT/cmdline-tools/latest" "$ANDROID_SDK_ROOT/cmdline-tools/cmdline-tools"
  unzip -q "$TMP_ZIP" -d "$ANDROID_SDK_ROOT/cmdline-tools"
  mv "$ANDROID_SDK_ROOT/cmdline-tools/cmdline-tools" "$ANDROID_SDK_ROOT/cmdline-tools/latest"
  rm -f "$TMP_ZIP"
fi
[ -x "$SDKMANAGER" ] || die "sdkmanager nicht gefunden unter $SDKMANAGER"

log "Akzeptiere SDK-Lizenzen und installiere Plattform-Tools"
yes | "$SDKMANAGER" --sdk_root="$ANDROID_SDK_ROOT" --licenses >/dev/null || true
retry 3 "$SDKMANAGER" --sdk_root="$ANDROID_SDK_ROOT" "platform-tools" \
  || die "Installation von platform-tools fehlgeschlagen."
# compileSdk 37: je nach SDK-Stand heißt das Paket android-37 oder android-37.0.
# Falls beides fehlschlägt, lädt Gradle (AGP) die Plattform bei akzeptierten Lizenzen selbst nach.
"$SDKMANAGER" --sdk_root="$ANDROID_SDK_ROOT" "platforms;android-37" 2>/dev/null \
  || "$SDKMANAGER" --sdk_root="$ANDROID_SDK_ROOT" "platforms;android-37.0" 2>/dev/null \
  || warn "Plattform 37 nicht per sdkmanager gefunden, Gradle lädt sie beim Build nach."

printf 'sdk.dir=%s\n' "$ANDROID_SDK_ROOT" > local.properties

# ---------------------------------------------------------------- 4. Signierschlüssel
get_prop() { grep -E "^$1=" keystore.properties | head -n1 | cut -d= -f2-; }

if [ ! -f keystore.properties ]; then
  log "Erzeuge eigenen Signierschlüssel (einmalig)"
  if [ -f my-fdroid.jks ]; then
    die "my-fdroid.jks existiert, aber keystore.properties fehlt. Lege keystore.properties nach keystore.properties.example an."
  fi
  PASS="$(python3 -c 'import secrets;print(secrets.token_urlsafe(24))')"
  # Passwort über die Umgebung statt über die Kommandozeile (sonst in "ps" für andere sichtbar),
  # und Schlüsseldatei von Anfang an nur für den Besitzer lesbar.
  (
    umask 077
    export FDROID_KS_PASS="$PASS"
    keytool -genkeypair -keystore my-fdroid.jks -alias fdroid \
      -keyalg RSA -keysize 4096 -validity 36500 \
      -storepass:env FDROID_KS_PASS -keypass:env FDROID_KS_PASS \
      -dname "CN=Self-built F-Droid, O=Private, C=DE"
  )
  (umask 077; cat > keystore.properties <<PROPS
storeFile=my-fdroid.jks
storePassword=$PASS
keyAlias=fdroid
keyPassword=$PASS
PROPS
  )
  chmod 600 keystore.properties my-fdroid.jks
  echo
  echo "WICHTIG: Sichere my-fdroid.jks und keystore.properties! Ohne diesen Schlüssel kannst du F-Droid"
  echo "später nicht mehr updaten, ohne es vorher zu deinstallieren."
else
  log "Verwende vorhandenen Schlüssel (keystore.properties)"
fi

KS_FILE="$(get_prop storeFile)"; KS_PASS="$(get_prop storePassword)"; KS_ALIAS="$(get_prop keyAlias)"
[ -f "$KS_FILE" ] || die "Keystore-Datei '$KS_FILE' (aus keystore.properties) nicht gefunden."
MY_CERT_SHA256="$(FDROID_KS_PASS="$KS_PASS" keytool -list -v -keystore "$KS_FILE" -storepass:env FDROID_KS_PASS -alias "$KS_ALIAS" 2>/dev/null \
  | awk '/SHA256:/ {print $2; exit}' | tr -d ':' | tr 'A-F' 'a-f')"
[ -n "$MY_CERT_SHA256" ] || die "Konnte das Zertifikat aus dem Keystore nicht lesen (Passwort/Alias in keystore.properties prüfen)."
echo "Zertifikat SHA-256 deines Schlüssels: $MY_CERT_SHA256"

# ---------------------------------------------------------------- 5. Build
chmod +x ./gradlew
GRADLE_ARGS=(--no-daemon --stacktrace "-Dorg.gradle.jvmargs=$GRADLE_JVMARGS")

if [ "$DO_SYNC" = 1 ]; then
  # Neue Bibliotheken (Shizuku, Dhizuku, HiddenApiBypass) in gradle/verification-metadata.xml eintragen.
  # Macht nichts, wenn sie schon drin stehen.
  log "Synchronisiere gradle/verification-metadata.xml"
  ./tools/sync-verification-metadata.sh
fi

if [ "$DO_CLEAN" = 1 ]; then
  log "gradlew clean"
  ./gradlew "${GRADLE_ARGS[@]}" clean
fi

GRADLE_TASKS=(:privileged-extension:assembleRelease :app:assembleFullDefaultRelease)
if [ "$DO_TV" = 1 ]; then
  GRADLE_TASKS+=(:app:assembleFullDefaultTv)
  log "Baue Privileged Extension und F-Droid (full, release) in zwei Versionen: normal und Android TV. Das dauert beim ersten Mal einige Minuten."
else
  log "Baue Privileged Extension und F-Droid (full, release). Das dauert beim ersten Mal einige Minuten."
fi
retry 2 ./gradlew "${GRADLE_ARGS[@]}" "${GRADLE_TASKS[@]}" \
  || die "Gradle-Build fehlgeschlagen. Die Fehlermeldung steht weiter oben und in $LOG_FILE."
./gradlew --stop >/dev/null 2>&1 || true

# ---------------------------------------------------------------- 6. Ergebnisse einsammeln
log "Sammle Ergebnisse in ./dist"
pick_apk() { # pick_apk <verzeichnis> <ipath-muster>...
  local dir=$1; shift
  local args=(-type f -name '*.apk' ! -name '*unsigned*')
  for p in "$@"; do args+=(-ipath "$p"); done
  find "$dir" "${args[@]}" 2>/dev/null | sort | head -n1
}
FDROID_APK="$(pick_apk app/build/outputs/apk/fullDefault/release '*')"
TV_APK=""
[ "$DO_TV" != 1 ] || TV_APK="$(pick_apk app/build/outputs/apk/fullDefault/tv '*')"
EXT_APK="$(pick_apk privileged-extension/build/outputs/apk/release '*')"
[ -n "$FDROID_APK" ] || die "Signierte F-Droid-APK nicht gefunden unter app/build/outputs/apk/fullDefault/release (wurde wirklich mit keystore.properties signiert?)."
{ [ "$DO_TV" != 1 ] || [ -n "$TV_APK" ]; } || die "Signierte Android-TV-APK nicht gefunden unter app/build/outputs/apk/fullDefault/tv."
[ -n "$EXT_APK" ] || die "Signierte Extension-APK nicht gefunden unter privileged-extension/build/outputs/apk/release."

rm -rf dist && mkdir -p dist
cp "$FDROID_APK" dist/F-Droid-own-signed.apk
DIST_APKS=(dist/F-Droid-own-signed.apk dist/F-Droid-Privileged-Extension.apk)
if [ -n "$TV_APK" ]; then
  cp "$TV_APK" dist/F-Droid-TV-own-signed.apk
  DIST_APKS+=(dist/F-Droid-TV-own-signed.apk)
fi
cp "$EXT_APK" dist/F-Droid-Privileged-Extension.apk
python3 tools/make_magisk_module.py "$EXT_APK" "$PROJECT_DIR/dist/fdroid-privileged-extension-own.zip"

# Alle APKs müssen mit DEINEM Schlüssel signiert sein. Sonst lehnt die Extension F-Droid ab.
APKSIGNER="$(find "$ANDROID_SDK_ROOT/build-tools" -name apksigner 2>/dev/null | sort -V | tail -n1 || true)"
if [ -n "$APKSIGNER" ]; then
  for apk in "${DIST_APKS[@]}"; do
    out="$("$APKSIGNER" verify --print-certs "$apk" 2>&1)" || die "Signaturprüfung fehlgeschlagen für $apk: $out"
    got="$(printf '%s\n' "$out" | awk '/certificate SHA-256 digest/ {print $NF; exit}' | tr -d ':' | tr 'A-F' 'a-f')"
    [ "$got" = "$MY_CERT_SHA256" ] \
      || die "$apk ist nicht mit deinem Schlüssel signiert (gefunden: ${got:-keins}, erwartet: $MY_CERT_SHA256)."
    echo "Signatur ok: $apk"
  done
else
  warn "apksigner nicht gefunden, Signatur wurde nicht geprüft."
fi

cat <<DONE

Fertig. Dateien in $PROJECT_DIR/dist:
  F-Droid-own-signed.apk                  -> aufs Handy/Tablet installieren (offizielles F-Droid vorher deinstallieren)
DONE
if [ -n "$TV_APK" ]; then
  cat <<DONE
  F-Droid-TV-own-signed.apk               -> auf den Android-TV installieren (gleicher Paketname, deshalb pro Gerät nur eine der beiden)
DONE
fi
cat <<DONE
  fdroid-privileged-extension-own.zip     -> in Magisk flashen, dann neu starten
  F-Droid-Privileged-Extension.apk        -> nur zur Info (steckt schon im Magisk-ZIP)

Per USB installieren (USB-Debugging an):
  adb install -r dist/F-Droid-own-signed.apk
DONE
if [ -n "$TV_APK" ]; then
  cat <<DONE

Auf den Android-TV per Netzwerk (Entwickleroptionen > USB-Debugging/Netzwerk-Debugging an):
  adb connect <IP-des-Fernsehers>:5555
  adb -s <IP-des-Fernsehers>:5555 install -r dist/F-Droid-TV-own-signed.apk
DONE
fi
