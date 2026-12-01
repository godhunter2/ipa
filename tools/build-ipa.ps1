#Requires -Version 5.1
<#
.SYNOPSIS
    Injects ./web into the unsigned shell IPA produced by GitHub Actions.

.DESCRIPTION
    The 1.2 GB of game assets are never pushed to GitHub: CI only builds the
    ~2 MB Swift wrapper. This script unzips that shell IPA, drops the game into
    Payload/<App>.app/web, and re-zips it as a real IPA.

    The result is still UNSIGNED - that is expected. Sideloadly (or AltStore)
    signs it with your Apple ID during installation.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\build-ipa.ps1 -ShellIpa .\VillageOfLewd-shell.ipa
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ShellIpa,
    [string]$WebDir,
    [string]$Output
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not $WebDir) { $WebDir = Join-Path $repoRoot 'web' }
if (-not $Output) { $Output = Join-Path $repoRoot 'VillageOfLewd.ipa' }

function Write-Step { param([string]$Text) Write-Host "==> $Text" -ForegroundColor Cyan }
function Write-Ok   { param([string]$Text) Write-Host "    $Text" -ForegroundColor DarkGray }

if (-not (Test-Path $ShellIpa)) { throw "Khong tim thay IPA: $ShellIpa" }
if (-not (Test-Path (Join-Path $WebDir 'index.html'))) {
    throw "Khong tim thay '$WebDir\index.html'. Chay tools\prepare-assets.ps1 truoc."
}

$ShellIpa = (Resolve-Path $ShellIpa).Path
$WebDir   = (Resolve-Path $WebDir).Path
$Output   = [System.IO.Path]::GetFullPath($Output)

$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('vlewd-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temp -Force | Out-Null

try {
    Write-Step "Giai nen $([System.IO.Path]::GetFileName($ShellIpa))"
    [System.IO.Compression.ZipFile]::ExtractToDirectory($ShellIpa, $temp)

    $app = Get-ChildItem $temp -Recurse -Directory -Filter '*.app' | Select-Object -First 1
    if (-not $app) { throw 'IPA khong hop le: khong co thu muc Payload/*.app' }

    $payload = Split-Path -Parent $app.FullName
    if ((Split-Path -Leaf $payload) -ne 'Payload') {
        throw "Cau truc IPA la ($($app.FullName)), can Payload/<App>.app"
    }

    Write-Step "Nhung web/ ($([math]::Round(((Get-ChildItem $WebDir -Recurse -File | Measure-Object Length -Sum).Sum / 1MB), 0)) MB) vao $($app.Name)"
    $target = Join-Path $app.FullName 'web'
    if (Test-Path $target) { Remove-Item $target -Recurse -Force }
    Copy-Item $WebDir $target -Recurse -Force

    if (-not (Test-Path (Join-Path $target 'data\System.json'))) {
        throw 'Copy that bai: thieu web\data\System.json'
    }

    Write-Step "Dong goi $([System.IO.Path]::GetFileName($Output))"
    if (Test-Path $Output) { Remove-Item $Output -Force }

    # KHONG dung ZipFile.CreateFromDirectory: tren .NET Framework (Windows) no
    # ghi ten entry bang dau '\' (Payload\App.app\...), sai chuan ZIP va lam
    # Sideloadly/AltStore tu choi IPA. Phai tu ghi entry voi '/'.
    $basePath = (Resolve-Path $temp).Path.TrimEnd('\', '/')
    $files = Get-ChildItem $temp -Recurse -File
    $total = $files.Count
    $done = 0

    $stream = [System.IO.File]::Open($Output, [System.IO.FileMode]::Create)
    $archive = New-Object System.IO.Compression.ZipArchive(
        $stream, [System.IO.Compression.ZipArchiveMode]::Create, $false
    )
    try {
        foreach ($file in $files) {
            $relative = $file.FullName.Substring($basePath.Length).TrimStart('\', '/').Replace('\', '/')
            $entry = $archive.CreateEntry($relative, [System.IO.Compression.CompressionLevel]::Fastest)
            $entry.LastWriteTime = [DateTimeOffset]$file.LastWriteTime

            $target = $entry.Open()
            $source = [System.IO.File]::OpenRead($file.FullName)
            try { $source.CopyTo($target) }
            finally { $source.Dispose(); $target.Dispose() }

            $done++
            if ($done % 500 -eq 0) { Write-Host "    $done / $total file" -ForegroundColor DarkGray }
        }
    }
    finally {
        $archive.Dispose()
        $stream.Dispose()
    }

    # ------------------------------------------------------------ verify
    Write-Step 'Kiem tra IPA'
    $check = [System.IO.Compression.ZipFile]::OpenRead($Output)
    try {
        $names = $check.Entries | ForEach-Object { $_.FullName }
        if ($names | Where-Object { $_.Contains('\') }) {
            throw 'IPA loi: entry dung dau \ thay vi /'
        }
        $appName = $app.Name
        foreach ($required in @(
            "Payload/$appName/Info.plist",
            "Payload/$appName/web/index.html",
            "Payload/$appName/web/data/System.json",
            "Payload/$appName/web/js/libs/effekseer.wasm"
        )) {
            if (-not ($names -contains $required)) { throw "IPA thieu entry: $required" }
        }
    }
    finally {
        $check.Dispose()
    }
    Write-Ok '  cau truc Payload/... dung chuan'

    $sizeMB = [math]::Round((Get-Item $Output).Length / 1MB, 0)
    Write-Host ''
    Write-Host '=== Xong ===' -ForegroundColor Green
    Write-Host "IPA: $Output ($sizeMB MB)"
    Write-Host ''
    Write-Host 'Buoc tiep theo:' -ForegroundColor DarkGray
    Write-Host '  1. Mo Sideloadly, keo file IPA vao.'
    Write-Host '  2. Nhap Apple ID, bam Start.'
    Write-Host '  3. Tren iPhone: Settings > General > VPN & Device Management > Trust.'
    Write-Host '  4. Free Apple ID = app het han sau 7 ngay, cu ky lai (save van con).'
}
finally {
    if (Test-Path $temp) { Remove-Item $temp -Recurse -Force -ErrorAction SilentlyContinue }
}
