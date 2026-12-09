<#
.SYNOPSIS
  Baut F-Droid (gepatcht, normale Android-Version UND Android-TV-Version) + Privileged Extension
  + Magisk-Modul unter Windows.
  Wird normalerweise ueber build-windows.bat im Projektordner gestartet.

.PARAMETER Rest
  --clean     vorher "gradlew clean"
  --no-sync   gradle\verification-metadata.xml nicht synchronisieren
  --no-tv     Android-TV-Version nicht bauen (spart Zeit)
  --help      Hilfe

  Umgebungsvariablen: MIN_FREE_GB (Standard 10), SKIP_NET_CHECK=1, ANDROID_SDK_ROOT,
  CMDLINE_TOOLS_VERSION, JAVA_HOME
#>
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest = @())

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest ist mit Fortschrittsbalken sehr langsam
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

$ProjectDir = Split-Path -Parent $PSScriptRoot
$LogFile = Join-Path $ProjectDir 'build-windows.log'

function Log([string]$m)  { Write-Host ""; Write-Host "==> $m" -ForegroundColor Cyan }
function Warn([string]$m) { Write-Host "Hinweis: $m" -ForegroundColor Yellow }
function Die([string]$m)  { throw $m }

# ------------------------------------------------------------------ Hilfsfunktionen

function Invoke-Retry([int]$Max, [scriptblock]$Block, [string]$What) {
    for ($i = 1; $i -le $Max; $i++) {
        try { & $Block; return } catch {
            if ($i -ge $Max) { throw }
            Warn "${What}: Versuch ${i}/${Max} fehlgeschlagen ($($_.Exception.Message)). Neuer Versuch in 10 s ..."
            Start-Sleep -Seconds 10
        }
    }
}

# Fuehrt ein Programm aus und wirft bei Exit-Code ungleich 0. stderr bleibt sichtbar (kein Abbruch).
function Invoke-Native([string]$Exe, [string[]]$Arguments, [string]$What) {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & $Exe @Arguments; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $old }
    if ($code -ne 0) { throw "$What ist fehlgeschlagen (Exit-Code $code)." }
}

# Gibt die Ausgabe (stdout+stderr) eines Programms zurueck, ohne bei stderr abzubrechen.
function Get-NativeOutput([string]$Exe, [string[]]$Arguments) {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { return (& $Exe @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $old }
}

# keytool bekommt das Passwort ueber eine Umgebungsvariable (":env"), nicht ueber die Kommandozeile
# (dort waere es in der Prozessliste sichtbar).
function Invoke-KeytoolWithPassword([string]$Keytool, [string[]]$Arguments, [string]$What, [string]$Password) {
    $env:FDROID_KS_PASS = $Password
    try { Invoke-Native $Keytool $Arguments $What } finally { Remove-Item -LiteralPath 'Env:\FDROID_KS_PASS' -ErrorAction SilentlyContinue }
}

# Schluesseldatei und Passwortdatei nur fuer den aktuellen Benutzer lesbar machen.
function Protect-SecretFile([string]$Path) {
    try {
        if ($IsLinux -or $IsMacOS) {
            & chmod 600 $Path
        } else {
            $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
            & icacls.exe $Path /inheritance:r /grant:r "${me}:(F)" | Out-Null
        }
    } catch { Warn "Zugriffsrechte fuer $Path konnten nicht eingeschraenkt werden: $($_.Exception.Message)" }
}

function Read-Properties([string]$Path) {
    $props = @{}
    foreach ($line in [IO.File]::ReadAllLines($Path)) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith('#')) { continue }
        $i = $t.IndexOf('=')
        if ($i -gt 0) { $props[$t.Substring(0, $i).Trim()] = $t.Substring($i + 1).Trim() }
    }
    return $props
}

function Get-JavaMajor([string]$JavaExe) {
    # Die Ausgabe kann mit Hinweiszeilen beginnen (z. B. "Picked up JAVA_TOOL_OPTIONS: ..."),
    # deshalb wird die ganze Ausgabe durchsucht und nicht nur die erste Zeile.
    $text = (Get-NativeOutput $JavaExe @('-version')) -join "`n"
    if ($text -match 'version "(\d+)(?:\.(\d+))?') {
        $major = [int]$Matches[1]
        if ($major -eq 1 -and $Matches[2]) { return [int]$Matches[2] }   # 1.8 = Java 8
        return $major
    }
    return 0
}

# Sucht ein JDK ab Version 17 (JAVA_HOME, Android Studio, uebliche Installationsordner, PATH).
function Find-Jdk {
    $exeExt = if ($IsLinux -or $IsMacOS) { '' } else { '.exe' }
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($env:JAVA_HOME) { $candidates.Add($env:JAVA_HOME) }
    foreach ($base in @($env:ProgramFiles, $env:LOCALAPPDATA, ${env:ProgramFiles(x86)})) {
        if (-not $base) { continue }
        foreach ($rel in @('Android\Android Studio\jbr', 'Programs\Android Studio\jbr', 'Android\Android Studio Preview\jbr')) {
            $candidates.Add((Join-Path $base $rel))
        }
        foreach ($vendor in @('Eclipse Adoptium', 'Java', 'Microsoft', 'Zulu', 'BellSoft', 'Amazon Corretto', 'OpenJDK')) {
            $dir = Join-Path $base $vendor
            if (Test-Path -LiteralPath $dir) {
                Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue |
                    ForEach-Object { $candidates.Add($_.FullName) }
            }
        }
    }
    $onPath = Get-Command "java$exeExt" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($onPath) {
        $real = (Get-Item -LiteralPath $onPath.Source).Target
        $src = if ($real) { $real } else { $onPath.Source }
        $candidates.Add((Split-Path -Parent (Split-Path -Parent $src)))
    }
    $best = $null
    foreach ($jdkHome in ($candidates | Select-Object -Unique)) {
        $java = Join-Path $jdkHome "bin\java$exeExt".Replace('\', [IO.Path]::DirectorySeparatorChar)
        $keytool = Join-Path $jdkHome "bin\keytool$exeExt".Replace('\', [IO.Path]::DirectorySeparatorChar)
        if (-not ((Test-Path -LiteralPath $java) -and (Test-Path -LiteralPath $keytool))) { continue }
        $major = Get-JavaMajor $java
        if ($major -ge 17 -and ((-not $best) -or $major -gt $best.Major)) {
            $best = [pscustomobject]@{ Home = $jdkHome; Major = $major }
        }
    }
    return $best
}

function Get-FreeGb([string]$Path) {
    try {
        $drive = (Get-Item -LiteralPath $Path).PSDrive
        if ($drive -and $null -ne $drive.Free) { return [int][math]::Floor($drive.Free / 1GB) }
    } catch { }
    return $null
}

function Get-TotalRamGb {
    try { return [int][math]::Floor((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB) } catch { return $null }
}

# SHA-256 des Zertifikats im Keystore (unabhaengig von der Sprache der keytool-Ausgabe)
function Get-KeystoreCertSha256([string]$Keytool, [string]$Keystore, [string]$Alias, [string]$StorePass) {
    $der = [IO.Path]::GetTempFileName()
    try {
        Remove-Item -LiteralPath $der -Force
        Invoke-KeytoolWithPassword $Keytool @('-exportcert', '-keystore', $Keystore, '-storepass:env', 'FDROID_KS_PASS', '-alias', $Alias, '-file', $der) 'keytool -exportcert' $StorePass
        return (Get-FileHash -LiteralPath $der -Algorithm SHA256).Hash.ToLowerInvariant()
    } finally {
        if (Test-Path -LiteralPath $der) { Remove-Item -LiteralPath $der -Force }
    }
}

# Erste signierte (nicht "unsigned") APK unterhalb von $Dir, deren Pfad alle Muster enthaelt.
function Find-SignedApk([string]$Dir, [string[]]$PathPatterns) {
    if (-not (Test-Path -LiteralPath $Dir)) { return $null }
    $files = Get-ChildItem -LiteralPath $Dir -Recurse -File -Filter '*.apk' |
        Where-Object { $_.Name -notlike '*unsigned*' } | Sort-Object FullName
    foreach ($f in $files) {
        $ok = $true
        foreach ($p in $PathPatterns) { if ($f.FullName -notlike $p) { $ok = $false } }
        if ($ok) { return $f.FullName }
    }
    return $null
}

function Get-ApkSignerCertSha256([string]$ApkSigner, [string]$Apk) {
    $out = Get-NativeOutput $ApkSigner @('verify', '--print-certs', $Apk)
    $text = $out -join "`n"
    if ($text -notmatch 'certificate SHA-256 digest:\s*([0-9a-fA-F:]+)') {
        throw "apksigner konnte die Signatur von $Apk nicht pruefen: $text"
    }
    return ($Matches[1] -replace ':', '').ToLowerInvariant()
}

# ------------------------------------------------------------------ Hauptablauf

function Invoke-Main {
    if ($Rest -contains '--help' -or $Rest -contains '-h' -or $Rest -contains '/?') {
        Get-Help $PSCommandPath -Detailed | Out-String | Write-Host
        return
    }
    foreach ($a in $Rest) {
        if ($a -notin @('--clean', '--no-sync', '--no-tv')) { Die "Unbekannte Option: $a" }
    }
    $doClean = $Rest -contains '--clean'
    $doSync = -not ($Rest -contains '--no-sync')
    $doTv = -not ($Rest -contains '--no-tv')

    Set-Location -LiteralPath $ProjectDir

    # ---- 0. Vorabpruefungen
    Log 'Pruefe System'
    $minFree = 10
    if ($env:MIN_FREE_GB -match '^\d+$') { $minFree = [int]$env:MIN_FREE_GB }
    $free = Get-FreeGb $ProjectDir
    $ram = Get-TotalRamGb
    if ($ProjectDir.Length -gt 70) {
        Warn "Der Projektpfad ist lang ($($ProjectDir.Length) Zeichen). Windows hat ein Pfadlimit von 260 Zeichen, der Build kann scheitern. Besser in einen kurzen Ordner entpacken, z. B. C:\fdroid."
    }
    Write-Host ("Freier Speicher: {0} GB, RAM: {1} GB" -f $(if ($null -ne $free) { $free } else { '?' }), $(if ($null -ne $ram) { $ram } else { '?' }))
    if ($null -ne $free -and $free -lt $minFree) {
        Die "Zu wenig freier Speicherplatz ($free GB). Es werden mindestens $minFree GB gebraucht (zum Aendern: set MIN_FREE_GB=<Zahl> vor dem Start)."
    }
    if ($null -ne $ram -and $ram -lt 6) { Warn "Nur $ram GB RAM. Der Build kann scheitern oder sehr langsam sein. Empfohlen: mindestens 8 GB." }
    $xmx = 4
    if ($null -ne $ram) { $xmx = [math]::Min(8, [math]::Max(3, [int][math]::Floor($ram * 6 / 10))) }
    $jvmArgs = "-Xmx${xmx}g -XX:MaxMetaspaceSize=1g -Dfile.encoding=UTF-8"
    $gradleArgs = @('--no-daemon', '--stacktrace', "-Dorg.gradle.jvmargs=$jvmArgs")

    # ---- 1. Java
    Log 'Suche Java (JDK 17 oder neuer)'
    $jdk = Find-Jdk
    if (-not $jdk) {
        Die ("Kein JDK 17+ gefunden. Installiere eines, z. B. in einer Eingabeaufforderung:`n" +
             "  winget install EclipseAdoptium.Temurin.21.JDK`n" +
             "oder installiere Android Studio (bringt ein JDK mit). Danach dieses Skript neu starten.")
    }
    $env:JAVA_HOME = $jdk.Home
    $env:PATH = (Join-Path $jdk.Home 'bin') + [IO.Path]::PathSeparator + $env:PATH
    $exeExt = if ($IsLinux -or $IsMacOS) { '' } else { '.exe' }
    $keytool = Join-Path (Join-Path $jdk.Home 'bin') "keytool$exeExt"
    Write-Host "Java $($jdk.Major) ($($jdk.Home))"

    # ---- 2. Internet
    if ($env:SKIP_NET_CHECK -ne '1') {
        Log 'Pruefe Internetverbindung'
        foreach ($h in @('dl.google.com', 'repo.maven.apache.org', 'services.gradle.org')) {
            try { Invoke-WebRequest -Uri "https://$h" -Method Head -TimeoutSec 25 -UseBasicParsing | Out-Null }
            catch {
                if ($_.Exception.Response) { continue }   # eine HTTP-Antwort (auch 404/405) heisst: Verbindung ok
                Die "Keine Verbindung zu $h. Internet/Proxy pruefen (oder set SKIP_NET_CHECK=1, wenn alles schon im Cache liegt)."
            }
        }
    }

    # ---- 3. Android SDK
    $sdk = $env:ANDROID_SDK_ROOT
    if (-not $sdk) { $sdk = $env:ANDROID_HOME }
    if (-not $sdk) { $sdk = Join-Path $env:LOCALAPPDATA 'Android\Sdk' }
    $env:ANDROID_SDK_ROOT = $sdk
    $env:ANDROID_HOME = $sdk
    $sdkmanager = Join-Path $sdk 'cmdline-tools\latest\bin\sdkmanager.bat'

    if (-not (Test-Path -LiteralPath $sdkmanager)) {
        Log 'Lade Android Command-line-Tools'
        $versions = @()
        if ($env:CMDLINE_TOOLS_VERSION) { $versions += $env:CMDLINE_TOOLS_VERSION }
        $versions += @('13114758', '11076708')
        $zip = Join-Path ([IO.Path]::GetTempPath()) 'cmdline-tools.zip'
        $ok = $false
        foreach ($v in $versions) {
            $url = "https://dl.google.com/android/repository/commandlinetools-win-${v}_latest.zip"
            Write-Host "Versuche $url"
            try {
                Invoke-Retry 3 { Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing } 'Download'
                Add-Type -AssemblyName System.IO.Compression.FileSystem
                [IO.Compression.ZipFile]::OpenRead($zip).Dispose()   # wirft, wenn das ZIP kaputt ist
                if ($env:CMDLINE_TOOLS_SHA256 -and ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $env:CMDLINE_TOOLS_SHA256.Trim())) {
                    throw 'SHA-256 des Downloads passt nicht zu CMDLINE_TOOLS_SHA256'
                }
                $ok = $true; break
            } catch { Warn "Version $v nicht nutzbar: $($_.Exception.Message)" }
        }
        if (-not $ok) { Die 'Download der Command-line-Tools fehlgeschlagen. Setze CMDLINE_TOOLS_VERSION=<Nummer> (siehe https://developer.android.com/studio#command-line-tools-only).' }
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ('cmdline-tools-' + [guid]::NewGuid().ToString('N'))
        Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
        $target = Join-Path $sdk 'cmdline-tools'
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        $latest = Join-Path $target 'latest'
        if (Test-Path -LiteralPath $latest) { Remove-Item -LiteralPath $latest -Recurse -Force }
        Move-Item -LiteralPath (Join-Path $tmp 'cmdline-tools') -Destination $latest
        Remove-Item -LiteralPath $tmp -Recurse -Force
        Remove-Item -LiteralPath $zip -Force
    }
    if (-not (Test-Path -LiteralPath $sdkmanager)) { Die "sdkmanager nicht gefunden unter $sdkmanager" }

    Log 'Akzeptiere SDK-Lizenzen und installiere Plattform-Tools'
    # sdkmanager fragt jede Lizenz einzeln ab: eine Datei mit vielen "y" als Eingabe umleiten
    $yes = Join-Path ([IO.Path]::GetTempPath()) 'yes.txt'
    [IO.File]::WriteAllText($yes, ((1..80 | ForEach-Object { 'y' }) -join "`r`n") + "`r`n")
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'cmd.exe'
    $psi.Arguments = "/c `"`"$sdkmanager`" --sdk_root=`"$sdk`" --licenses < `"$yes`"`""
    $psi.UseShellExecute = $false
    if (-not ($IsLinux -or $IsMacOS)) {
        $p = [Diagnostics.Process]::Start($psi); $p.WaitForExit()
    }
    Remove-Item -LiteralPath $yes -Force -ErrorAction SilentlyContinue
    Invoke-Retry 3 { Invoke-Native $sdkmanager @("--sdk_root=$sdk", 'platform-tools') 'sdkmanager platform-tools' } 'sdkmanager'
    # compileSdk 37: je nach SDK-Stand heisst das Paket android-37 oder android-37.0.
    # Falls beides fehlschlaegt, laedt Gradle (AGP) die Plattform bei akzeptierten Lizenzen selbst nach.
    $platformOk = $false
    foreach ($pkg in @('platforms;android-37', 'platforms;android-37.0')) {
        try { Invoke-Native $sdkmanager @("--sdk_root=$sdk", $pkg) "sdkmanager $pkg"; $platformOk = $true; break } catch { }
    }
    if (-not $platformOk) { Warn 'Plattform 37 nicht per sdkmanager gefunden, Gradle laedt sie beim Build nach.' }

    # local.properties: Gradle erwartet "/" statt "\" (sonst muessten alle Backslashes verdoppelt werden)
    $utf8NoBom = New-Object Text.UTF8Encoding($false)
    [IO.File]::WriteAllText((Join-Path $ProjectDir 'local.properties'), ('sdk.dir=' + ($sdk -replace '\\', '/') + "`n"), $utf8NoBom)

    # ---- 4. Signierschluessel
    $propsFile = Join-Path $ProjectDir 'keystore.properties'
    if (-not (Test-Path -LiteralPath $propsFile)) {
        Log 'Erzeuge eigenen Signierschluessel (einmalig)'
        if (Test-Path -LiteralPath (Join-Path $ProjectDir 'my-fdroid.jks')) {
            Die 'my-fdroid.jks existiert, aber keystore.properties fehlt. Lege keystore.properties nach keystore.properties.example an.'
        }
        $bytes = New-Object byte[] 18
        [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $pass = ($bytes | ForEach-Object { $_.ToString('x2') }) -join ''
        Invoke-KeytoolWithPassword $keytool @('-genkeypair', '-keystore', 'my-fdroid.jks', '-alias', 'fdroid', '-keyalg', 'RSA', '-keysize', '4096',
            '-validity', '36500', '-storepass:env', 'FDROID_KS_PASS', '-keypass:env', 'FDROID_KS_PASS', '-dname', 'CN=Self-built F-Droid, O=Private, C=DE') 'keytool -genkeypair' $pass
        Protect-SecretFile (Join-Path $ProjectDir 'my-fdroid.jks')
        $text = "storeFile=my-fdroid.jks`nstorePassword=$pass`nkeyAlias=fdroid`nkeyPassword=$pass`n"
        [IO.File]::WriteAllText($propsFile, $text, $utf8NoBom)
        Protect-SecretFile $propsFile
        Write-Host ''
        Write-Host 'WICHTIG: Sichere my-fdroid.jks und keystore.properties! Ohne diesen Schluessel kannst du F-Droid'
        Write-Host 'spaeter nicht mehr updaten, ohne es vorher zu deinstallieren.'
    } else {
        Log 'Verwende vorhandenen Schluessel (keystore.properties)'
    }
    $props = Read-Properties $propsFile
    foreach ($k in 'storeFile', 'storePassword', 'keyAlias', 'keyPassword') {
        if (-not $props.ContainsKey($k)) { Die "In keystore.properties fehlt der Eintrag '$k'." }
    }
    $ksPath = Join-Path $ProjectDir $props['storeFile']
    if (-not (Test-Path -LiteralPath $ksPath)) { Die "Keystore-Datei '$($props['storeFile'])' (aus keystore.properties) nicht gefunden." }
    $myCert = Get-KeystoreCertSha256 $keytool $ksPath $props['keyAlias'] $props['storePassword']
    Write-Host "Zertifikat SHA-256 deines Schluessels: $myCert"

    # ---- 5. Build
    $gradlew = Join-Path $ProjectDir 'gradlew.bat'
    if ($doSync) {
        Log 'Synchronisiere gradle\verification-metadata.xml'
        $meta = Join-Path $ProjectDir 'gradle\verification-metadata.xml'
        $metaText = Get-Content -LiteralPath $meta -Raw
        $synced = ($metaText -match 'group="dev\.rikka\.shizuku"') -and ($metaText -match 'name="Dhizuku-API"') -and ($metaText -match 'group="org\.lsposed\.hiddenapibypass"')
        if ($synced) {
            Write-Host 'verification-metadata.xml enthaelt die neuen Bibliotheken bereits.'
        } else {
            $backup = "$meta.bak"
            Copy-Item -LiteralPath $meta -Destination $backup -Force
            try {
                Write-Host '(Das ist gleichzeitig ein kompletter Build und dauert einige Minuten.)'
                Invoke-Native $gradlew ($gradleArgs + @('--write-verification-metadata', 'sha256', ':app:assembleFullDefaultRelease', ':app:assembleFullDefaultTv', ':privileged-extension:assembleRelease')) 'Gradle (Pruefsummen schreiben)'
                $after = Get-Content -LiteralPath $meta -Raw
                if ($after -notmatch 'group="dev\.rikka\.shizuku"') { throw 'Die neuen Bibliotheken wurden nicht in verification-metadata.xml eingetragen.' }
                [xml](Get-Content -LiteralPath $meta -Raw) | Out-Null   # muss gueltiges XML sein
            } catch {
                Copy-Item -LiteralPath $backup -Destination $meta -Force
                Warn 'Urspruengliche verification-metadata.xml wurde wiederhergestellt.'
                throw
            }
        }
    }
    if ($doClean) {
        Log 'gradlew clean'
        Invoke-Native $gradlew ($gradleArgs + @('clean')) 'gradlew clean'
    }
    $gradleTasks = @(':privileged-extension:assembleRelease', ':app:assembleFullDefaultRelease')
    if ($doTv) {
        $gradleTasks += ':app:assembleFullDefaultTv'
        Log 'Baue Privileged Extension und F-Droid (full, release) in zwei Versionen: normal und Android TV. Das dauert beim ersten Mal einige Minuten.'
    } else {
        Log 'Baue Privileged Extension und F-Droid (full, release). Das dauert beim ersten Mal einige Minuten.'
    }
    Invoke-Retry 2 { Invoke-Native $gradlew ($gradleArgs + $gradleTasks) 'Gradle-Build' } 'Gradle-Build'
    try { & $gradlew --stop *> $null } catch { }

    # ---- 6. Ergebnisse einsammeln
    Log 'Sammle Ergebnisse in .\dist'
    $fdroidApk = Find-SignedApk (Join-Path $ProjectDir 'app\build\outputs\apk\fullDefault\release') @('*')
    $tvApk = $null
    if ($doTv) { $tvApk = Find-SignedApk (Join-Path $ProjectDir 'app\build\outputs\apk\fullDefault\tv') @('*') }
    $extApk = Find-SignedApk (Join-Path $ProjectDir 'privileged-extension\build\outputs\apk\release') @('*')
    if (-not $fdroidApk) { Die 'Signierte F-Droid-APK nicht gefunden unter app\build\outputs\apk\fullDefault\release (wurde wirklich mit keystore.properties signiert?).' }
    if ($doTv -and -not $tvApk) { Die 'Signierte Android-TV-APK nicht gefunden unter app\build\outputs\apk\fullDefault\tv.' }
    if (-not $extApk) { Die 'Signierte Extension-APK nicht gefunden unter privileged-extension\build\outputs\apk\release.' }
    $dist = Join-Path $ProjectDir 'dist'
    if (Test-Path -LiteralPath $dist) { Remove-Item -LiteralPath $dist -Recurse -Force }
    New-Item -ItemType Directory -Path $dist | Out-Null
    Copy-Item -LiteralPath $fdroidApk -Destination (Join-Path $dist 'F-Droid-own-signed.apk')
    Copy-Item -LiteralPath $extApk -Destination (Join-Path $dist 'F-Droid-Privileged-Extension.apk')
    $distApks = @('F-Droid-own-signed.apk', 'F-Droid-Privileged-Extension.apk')
    if ($tvApk) {
        Copy-Item -LiteralPath $tvApk -Destination (Join-Path $dist 'F-Droid-TV-own-signed.apk')
        $distApks += 'F-Droid-TV-own-signed.apk'
    }
    & (Join-Path $PSScriptRoot 'make_magisk_module.ps1') -Apk $extApk -Out (Join-Path $dist 'fdroid-privileged-extension-own.zip')

    # Alle APKs muessen mit DEINEM Schluessel signiert sein. Sonst lehnt die Extension F-Droid ab.
    $apksigner = Get-ChildItem -Path (Join-Path $sdk 'build-tools') -Filter 'apksigner.bat' -Recurse -ErrorAction SilentlyContinue |
        Sort-Object { try { [version]$_.Directory.Name } catch { [version]'0.0' } } | Select-Object -Last 1
    if ($apksigner) {
        foreach ($name in $distApks) {
            $got = Get-ApkSignerCertSha256 $apksigner.FullName (Join-Path $dist $name)
            if ($got -ne $myCert) { Die "$name ist nicht mit deinem Schluessel signiert (gefunden: $got, erwartet: $myCert)." }
            Write-Host "Signatur ok: $name"
        }
    } else {
        Warn 'apksigner nicht gefunden, Signatur wurde nicht geprueft.'
    }

    Write-Host @"

Fertig. Dateien in $dist :
  F-Droid-own-signed.apk                  -> aufs Handy/Tablet installieren (offizielles F-Droid vorher deinstallieren)
"@
    if ($tvApk) {
        Write-Host '  F-Droid-TV-own-signed.apk               -> auf den Android-TV installieren (gleicher Paketname, deshalb pro Geraet nur eine der beiden)'
    }
    Write-Host @"
  fdroid-privileged-extension-own.zip     -> in Magisk flashen, dann neu starten
  F-Droid-Privileged-Extension.apk        -> nur zur Info (steckt schon im Magisk-ZIP)

Per USB installieren (USB-Debugging an):
  adb install -r dist\F-Droid-own-signed.apk
"@
    if ($tvApk) {
        Write-Host @"

Auf den Android-TV per Netzwerk (Entwickleroptionen > USB-Debugging/Netzwerk-Debugging an):
  adb connect <IP-des-Fernsehers>:5555
  adb -s <IP-des-Fernsehers>:5555 install -r dist\F-Droid-TV-own-signed.apk
"@
    }
}

# Beim Einbinden mit ". .\build-windows.ps1" (z. B. fuer Tests) wird nichts ausgefuehrt.
if ($MyInvocation.InvocationName -ne '.' -and -not $env:BUILD_WINDOWS_NO_MAIN) {
    $exit = 0
    $transcribing = $false
    Write-Host ''
    Write-Host ("F-Droid Build (Windows) - PowerShell $($PSVersionTable.PSVersion) auf $([Environment]::OSVersion.VersionString)") -ForegroundColor Cyan
    try {
        # Das Log ist nur eine Hilfe: wenn es nicht geschrieben werden kann, laeuft der Build trotzdem.
        try { Start-Transcript -Path $LogFile -Append -Force | Out-Null; $transcribing = $true }
        catch { Warn "Log-Datei konnte nicht geschrieben werden ($($_.Exception.Message)). Der Build laeuft trotzdem." }
        if ($PSVersionTable.PSVersion.Major -lt 5) { Die 'Windows PowerShell 5.1 oder neuer wird benoetigt.' }
        Invoke-Main
    } catch {
        Write-Host ""
        Write-Host "Fehler: $($_.Exception.Message)" -ForegroundColor Red
        # Position nur bei unerwarteten .NET-Fehlern (nicht bei unseren eigenen Meldungen per throw/Die)
        if ($_.Exception.GetType().FullName -ne 'System.Management.Automation.RuntimeException' -and $_.InvocationInfo -and $_.InvocationInfo.PositionMessage) {
            Write-Host $_.InvocationInfo.PositionMessage -ForegroundColor DarkGray
        }
        Write-Host "Details in $LogFile" -ForegroundColor Red
        $exit = 1
    } finally {
        if ($transcribing) { try { Stop-Transcript | Out-Null } catch { } }
    }
    exit $exit
}
