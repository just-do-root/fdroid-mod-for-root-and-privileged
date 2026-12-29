<#
.SYNOPSIS
  Packt die gebaute Privileged-Extension-APK in ein Magisk/KernelSU-Modul (ZIP).

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\make_magisk_module.ps1 -Apk C:\pfad\extension.apk -Out fdroid-privileged-extension-own.zip

  Windows-Besonderheiten, die hier beachtet werden (daher kein Compress-Archive):
  * Eintragsnamen im ZIP muessen "/" als Trenner haben, nicht "\".
  * Die Skripte im Modul muessen Unix-Zeilenenden (LF) haben, sonst startet der Installer nicht.
#>
param(
    [Parameter(Mandatory = $true)][string]$Apk,
    [string]$Out = ""
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$root = Split-Path -Parent $PSScriptRoot
if (-not $Out) { $Out = Join-Path $root 'fdroid-privileged-extension-own.zip' }
$template = Join-Path $PSScriptRoot 'magisk-module-template'
$apkInModule = 'system/priv-app/F-DroidPrivilegedExtension/F-DroidPrivilegedExtension.apk'

if (-not (Test-Path -LiteralPath $Apk -PathType Leaf)) { throw "APK nicht gefunden: $Apk" }
if (-not (Test-Path -LiteralPath $template -PathType Container)) { throw "Vorlage nicht gefunden: $template" }

$Apk = (Resolve-Path -LiteralPath $Apk).Path
$Out = [IO.Path]::GetFullPath($Out)
if (Test-Path -LiteralPath $Out) { Remove-Item -LiteralPath $Out -Force }

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$xml = 'system/etc/permissions/privapp-permissions-org.fdroid.fdroid.privileged.xml'
$hashes = New-Object System.Text.StringBuilder
$sha = [Security.Cryptography.SHA256]::Create()

function Add-Entry($zip, [string]$name, [byte[]]$bytes, [bool]$executable) {
    if ($name -eq $xml -or $name -eq $apkInModule) {
        $digest = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
        [void]$hashes.Append("$digest  $name`n")
    }
    $entry = $zip.CreateEntry($name, [IO.Compression.CompressionLevel]::Optimal)
    try {
        # Unix-Rechte im ZIP (0755 bzw. 0644 als normale Datei)
        $mode = if ($executable) { 0x81ED } else { 0x81A4 }
        $entry.ExternalAttributes = ($mode -shl 16)
    } catch {
        # aeltere .NET-Versionen kennen ExternalAttributes nicht, Magisk kommt auch ohne klar
    }
    $stream = $entry.Open()
    try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
}

$zip = [IO.Compression.ZipFile]::Open($Out, [IO.Compression.ZipArchiveMode]::Create)
try {
    # Keine lokalen Aktivierungsdateien, Logs oder veralteten Startskripte einpacken.
    $installer = 'META-INF/com/google/android'
    $entries = @("$installer/update-binary", "$installer/updater-script", 'module.prop',
                 'post-mount.sh', 'mount-lib.sh', $xml)
    foreach ($relative in $entries) {
        $text = [IO.File]::ReadAllText((Join-Path $template $relative)) -replace "`r`n", "`n" -replace "`r", "`n"
        $executable = ($relative -like '*update-binary') -or ($relative -eq 'post-mount.sh')
        Add-Entry $zip $relative ($utf8NoBom.GetBytes($text)) $executable
    }
    Add-Entry $zip $apkInModule ([IO.File]::ReadAllBytes($Apk)) $false
    Add-Entry $zip 'payload.sha256' ($utf8NoBom.GetBytes($hashes.ToString())) $false
} finally {
    $sha.Dispose()
    $zip.Dispose()
}

Write-Host "Erstellt: $Out"
