#Requires -Version 5.1
<#
.SYNOPSIS
    One-shot pipeline: assets -> shell IPA -> final IPA.

.DESCRIPTION
    Runs prepare-assets.ps1 (only when web/ is missing), finds the newest small
    .ipa produced by GitHub Actions, and injects the game into it.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\build-all.ps1

.EXAMPLE
    # assets already prepared, IPA is elsewhere
    powershell -ExecutionPolicy Bypass -File tools\build-all.ps1 `
        -ShellIpa "D:\ci\VillageOfLewd-shell.ipa" -SkipAssets
#>
[CmdletBinding()]
param(
    [string]$ShellIpa,
    [switch]$SkipAssets,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$webDir = Join-Path $repoRoot 'web'

function Write-Step { param([string]$Text) Write-Host "`n==> $Text" -ForegroundColor Cyan }

# ---------------------------------------------------------------- 1. assets
$assetsReady = Test-Path (Join-Path $webDir 'data\System.json')

if ($SkipAssets) {
    if (-not $assetsReady) { throw "web/ chua co asset, khong the bo qua (-SkipAssets)." }
    Write-Step 'Bo qua buoc asset'
}
elseif ($assetsReady -and -not $Force) {
    Write-Step "Asset da san sang ($([math]::Round(((Get-ChildItem $webDir -Recurse -File | Measure-Object Length -Sum).Sum/1MB),0)) MB) - dung -Force de lam lai"
}
else {
    Write-Step 'Buoc 1/2: copy + patch asset'
    & (Join-Path $PSScriptRoot 'prepare-assets.ps1')
}

# ---------------------------------------------------------------- 2. shell IPA
if (-not $ShellIpa) {
    Write-Step 'Tim shell IPA'
    $searchDirs = @((Join-Path $env:USERPROFILE 'Downloads'), $repoRoot) | Where-Object { Test-Path $_ }
    $candidates = @()
    foreach ($dir in $searchDirs) {
        $candidates += Get-ChildItem $dir -Filter '*.ipa' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Length -lt 200MB }
    }

    $candidates = $candidates | Sort-Object LastWriteTime -Descending
    if (-not $candidates) { $candidates = @() }

    if ($candidates.Count -eq 0) {
        throw @"
Khong tim thay shell IPA (~1 MB) trong:
  $($searchDirs -join "`n  ")

Hay lam theo thu tu:
  1. Push folder nay len GitHub, chay workflow 'build-ios'.
  2. Tai artifact 'VillageOfLewd-shell-ipa', giai nen duoc VillageOfLewd-shell.ipa.
  3. Chay lai:  tools\build-all.ps1 -ShellIpa <duong-dan-toi-shell.ipa>
"@
    }

    $ShellIpa = $candidates[0].FullName
    Write-Host "    dung: $ShellIpa ($([math]::Round($candidates[0].Length/1KB,0)) KB, $($candidates[0].LastWriteTime))" -ForegroundColor DarkGray
}

# ---------------------------------------------------------------- 3. final IPA
Write-Step 'Buoc 2/2: nhung asset + dong goi IPA'
& (Join-Path $PSScriptRoot 'build-ipa.ps1') -ShellIpa $ShellIpa -WebDir $webDir

$final = Join-Path $repoRoot 'VillageOfLewd.ipa'
if (Test-Path $final) {
    Write-Host "`nSan sang cai: $final" -ForegroundColor Green
}
