#Requires -Version 5.1
<#
.SYNOPSIS
    Fetches VillageOfLewd-shell.ipa from the "build" branch published by CI.

.DESCRIPTION
    GitHub Actions pushes the ~1 MB unsigned shell IPA to an orphan "build"
    branch after every successful run, so it can be retrieved with plain git
    (works on private repos, no token in the URL, no artifact UI clicking).

    Uses `git archive` so the binary is never piped through PowerShell's
    text pipeline.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\fetch-shell.ps1
#>
[CmdletBinding()]
param(
    [string]$Remote = 'origin',
    [string]$Branch = 'build',
    [string]$FileName = 'VillageOfLewd-shell.ipa',
    [string]$OutFile
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not $OutFile) { $OutFile = Join-Path (Split-Path -Parent $repoRoot) 'VillageOfLewd-shell.ipa' }

$env:Path = [System.Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
            [System.Environment]::GetEnvironmentVariable('Path', 'User')

Push-Location $repoRoot
$tmpZip = Join-Path ([System.IO.Path]::GetTempPath()) ('shell-' + [guid]::NewGuid().ToString('N') + '.zip')
try {
    Write-Host "==> git fetch $Remote $Branch" -ForegroundColor Cyan
    git fetch $Remote $Branch
    if ($LASTEXITCODE -ne 0) {
        throw "Nhanh '$Branch' chua ton tai. Workflow 'build-ios' chua chay xong hoac da loi."
    }

    git archive --format=zip --output=$tmpZip "FETCH_HEAD" "$FileName"
    if ($LASTEXITCODE -ne 0) { throw 'git archive that bai' }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $extract = Join-Path ([System.IO.Path]::GetTempPath()) ('shell-' + [guid]::NewGuid().ToString('N'))
    [System.IO.Compression.ZipFile]::ExtractToDirectory($tmpZip, $extract)

    $src = Join-Path $extract $FileName
    if (-not (Test-Path $src)) { throw "Khong thay $FileName trong nhanh $Branch" }

    Copy-Item $src $OutFile -Force
    Remove-Item $extract -Recurse -Force -ErrorAction SilentlyContinue

    $kb = [math]::Round((Get-Item $OutFile).Length / 1KB)
    Write-Host "OK: $OutFile ($kb KB)" -ForegroundColor Green
}
finally {
    if (Test-Path $tmpZip) { Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue }
    Pop-Location
}
