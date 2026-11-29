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

function Add-Entry($zip, [string]$name, [byte[]]$bytes, [bool]$executable) {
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
    $templateRoot = (Resolve-Path -LiteralPath $template).Path.TrimEnd('\', '/')
    Get-ChildItem -LiteralPath $templateRoot -Recurse -File | Sort-Object FullName | ForEach-Object {
        $relative = $_.FullName.Substring($templateRoot.Length).TrimStart('\', '/') -replace '\\', '/'
        # alle Dateien der Vorlage sind Text: Zeilenenden auf LF zwingen (Git unter Windows macht oft CRLF)
        $text = [IO.File]::ReadAllText($_.FullName) -replace "`r`n", "`n" -replace "`r", "`n"
        Add-Entry $zip $relative ($utf8NoBom.GetBytes($text)) ($relative -like '*update-binary')
    }
    Add-Entry $zip $apkInModule ([IO.File]::ReadAllBytes($Apk)) $false
} finally {
    $zip.Dispose()
}

Write-Host "Erstellt: $Out"
