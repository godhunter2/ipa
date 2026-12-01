#Requires -Version 5.1
<#
.SYNOPSIS
    Copies the RPG Maker MZ game into ./web and applies the iOS patches.

.DESCRIPTION
    The source folder is an NW.js package: Game.exe + nw.dll + *.pak are just the
    Chromium shell and are never copied. What lands in ./web is the actual game:
    HTML + JS + PNG + OGG.

    Patches applied:
      1. js/main.js   - Effekseer WASM failure no longer blocks SceneManager.run()
                        (on iOS a wrong MIME type would leave the game stuck on
                        the loading spinner forever).
      2. index.html   - viewport-fit=cover + full-bleed black layout so the
                        canvas is not offset by the notch / safe area.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\prepare-assets.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\prepare-assets.ps1 `
        -Source "D:\games\Village of Lewd Customs-game"
#>
[CmdletBinding()]
param(
    [string]$Source = 'C:\Users\thuan\Downloads\Village of Lewd Customs-game',
    [string]$Destination
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not $Destination) { $Destination = Join-Path $repoRoot 'web' }

function Write-Step { param([string]$Text) Write-Host "==> $Text" -ForegroundColor Cyan }
function Write-Ok   { param([string]$Text) Write-Host "    $Text" -ForegroundColor DarkGray }

# ---------------------------------------------------------------- validation
if (-not (Test-Path (Join-Path $Source 'js\rmmz_core.js'))) {
    throw "Khong tim thay js\rmmz_core.js trong '$Source'. Day khong phai game RPG Maker MZ."
}
if (-not (Test-Path (Join-Path $Source 'index.html'))) {
    throw "Khong tim thay index.html trong '$Source'."
}

Write-Step "Source      : $Source"
Write-Step "Destination : $Destination"

# ---------------------------------------------------------------- clean
if (Test-Path $Destination) {
    Write-Step 'Xoa web/ cu'
    Remove-Item $Destination -Recurse -Force
}
New-Item -ItemType Directory -Path $Destination -Force | Out-Null

# ---------------------------------------------------------------- copy
# NW.js / Chromium runtime, patch tools and locale packs are NOT game content.
$directories = @('css', 'js', 'data', 'img', 'audio', 'effects', 'fonts', 'icon', '.dazedtl')
$files       = @('index.html', 'credits.html')

Write-Step 'Copy game files'
foreach ($dir in $directories) {
    $src = Join-Path $Source $dir
    if (-not (Test-Path $src)) {
        Write-Warning "Bo qua '$dir' (khong ton tai)"
        continue
    }
    $dst = Join-Path $Destination $dir
    robocopy $src $dst /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy that bai cho '$dir' (ma $LASTEXITCODE)" }
    Write-Ok "  $dir"
}

foreach ($file in $files) {
    $src = Join-Path $Source $file
    if (Test-Path $src) {
        Copy-Item $src (Join-Path $Destination $file) -Force
        Write-Ok "  $file"
    }
}

# ---------------------------------------------------------------- patching
function Invoke-RegexPatch {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string]$Replacement,
        [Parameter(Mandatory)][string]$Label,
        [string]$SkipIfContains
    )

    $text = [System.IO.File]::ReadAllText($Path)
    if ($SkipIfContains -and $text.Contains($SkipIfContains)) {
        Write-Ok "  $Label (da patch truoc do, bo qua)"
        return
    }

    $regex = New-Object System.Text.RegularExpressions.Regex $Pattern, 'Singleline'
    $patched = $regex.Replace($text, $Replacement, 1)
    if ($patched -eq $text) {
        throw "Patch '$Label' khong khop voi $Path - co the ban game da khac."
    }

    [System.IO.File]::WriteAllText($Path, $patched, (New-Object System.Text.UTF8Encoding($false)))
    Write-Ok "  $Label"
}

Write-Step 'Ap patch cho iOS'

$mainJs = Join-Path $Destination 'js\main.js'
Invoke-RegexPatch -Path $mainJs -Label 'main.js: boot khong phu thuoc Effekseer WASM' `
    -Pattern 'onEffekseerError\(\)\s*\{\s*this\.printError\("Failed to load",\s*effekseerWasmUrl\);\s*\}' `
    -SkipIfContains '[ios] Effekseer' `
    -Replacement @'
onEffekseerError() {
        // [iOS] A WASM / MIME problem must never block the boot sequence:
        // SceneManager.run() is normally only called from onEffekseerLoad().
        console.warn("[ios] Effekseer runtime unavailable - booting without effects.");
        this.eraseLoadingSpinner();
        SceneManager.run(Scene_Boot);
    }
'@

$indexHtml = Join-Path $Destination 'index.html'
Invoke-RegexPatch -Path $indexHtml -Label 'index.html: viewport day du' `
    -Pattern '<meta name="viewport" content="user-scalable=no">' `
    -SkipIfContains 'viewport-fit=cover' `
    -Replacement '<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover, shrink-to-fit=no">'

Invoke-RegexPatch -Path $indexHtml -Label 'index.html: layout full-bleed + safe area' `
    -Pattern '</head>' `
    -SkipIfContains 'id="ios-shell"' `
    -Replacement @'
    <style id="ios-shell">
        html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            height: 100%;
            overflow: hidden;
            background: #000;
            -webkit-user-select: none;
            -webkit-touch-callout: none;
            -webkit-tap-highlight-color: transparent;
            overscroll-behavior: none;
        }
        canvas { image-rendering: auto; }
    </style>
</head>
'@

# ---------------------------------------------------------------- report
$total = (Get-ChildItem $Destination -Recurse -File | Measure-Object Length -Sum).Sum
$js    = Get-ChildItem (Join-Path $Destination 'js') -Recurse -File | Measure-Object Length -Sum
$img   = Get-ChildItem (Join-Path $Destination 'img') -Recurse -File | Measure-Object Length -Sum
$audio = Get-ChildItem (Join-Path $Destination 'audio') -Recurse -File | Measure-Object Length -Sum

Write-Host ''
Write-Host '=== Xong ===' -ForegroundColor Green
'{0,-10} {1,10:N0} MB' -f 'Tong',   ($total / 1MB)
'{0,-10} {1,10:N0} MB' -f 'img',    ($img.Sum / 1MB)
'{0,-10} {1,10:N0} MB' -f 'audio',  ($audio.Sum / 1MB)
'{0,-10} {1,10:N0} MB' -f 'js',     ($js.Sum / 1MB)
Write-Host ''
Write-Host 'Da bo: Game.exe, nw.dll, *.pak, *.dll, icudtl.dat, swiftshader/, locales/ (locale pack Chromium)' -ForegroundColor DarkGray
