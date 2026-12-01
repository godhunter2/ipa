#Requires -Version 5.1
<#
.SYNOPSIS
    Adds the GitHub remote and pushes the wrapper repo (code only, ~40 KB).

.DESCRIPTION
    Accepts a full URL or the shorthand "user/repo".
    Git Credential Manager opens a browser window for the GitHub login on the
    first push; no personal access token needed.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\push-to-github.ps1 thuan\village-lewd-ios
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Repo,
    [string]$Branch = 'main'
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot

# Make sure a freshly installed git is visible in this session.
$env:Path = [System.Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
            [System.Environment]::GetEnvironmentVariable('Path', 'User')

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'Khong tim thay git. Cai bang: winget install --id Git.Git -e'
}

$url = if ($Repo -match '^https?://') { $Repo }
       elseif ($Repo -match '^git@')  { $Repo }
       else { "https://github.com/$($Repo.Trim('/')).git" }

Push-Location $repoRoot
try {
    if (-not (Test-Path (Join-Path $repoRoot '.git'))) {
        git init -b $Branch | Out-Null
        git add -A
        git commit -q -m 'iOS wrapper'
    }

    $existing = git remote 2>$null
    if ($existing -contains 'origin') {
        git remote set-url origin $url
    } else {
        git remote add origin $url
        Write-Host "Them remote: $url" -ForegroundColor Cyan
    }

    # Never push the 1.2 GB of assets.
    if (git ls-files --error-unmatch 'web/index.html' 2>$null) {
        throw 'web/ dang duoc track - kiem tra .gitignore truoc khi push.'
    }

    Write-Host 'Dang push... (lan dau se mo trinh duyet de dang nhap GitHub)' -ForegroundColor Cyan
    git push -u origin $Branch

    Write-Host ''
    Write-Host 'Xong. Mo: https://github.com/' + ($url -replace '^https://github\.com/','' -replace '\.git$','') + '/actions' -ForegroundColor Green
}
finally {
    Pop-Location
}
