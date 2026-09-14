#requires -Version 5.1
<#
.SYNOPSIS
    Build the single-file setup: dist\dh-env-<date>.exe

.DESCRIPTION
    1. ensures payload/ is present (calls build-bundle.ps1 if needed)
    2. locates ISCC.exe (installs Inno Setup via winget when missing)
    3. compiles installer.iss

.EXAMPLE
    .\build-installer.ps1
#>
[CmdletBinding()]
param([switch]$SkipPayload)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $root

if (-not $SkipPayload) {
    $have = Get-ChildItem (Join-Path $root 'payload') -File -ErrorAction SilentlyContinue
    if (-not $have) {
        Write-Host 'payload missing -> running build-bundle.ps1' -ForegroundColor Yellow
        & (Join-Path $root 'build-bundle.ps1')
    }
}

function Find-Iscc {
    $cands = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
        (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe')
    )
    foreach ($c in $cands) { if ($c -and (Test-Path $c)) { return $c } }
    return $null
}

$iscc = Find-Iscc
if (-not $iscc) {
    Write-Host 'Inno Setup not found -> installing via winget...' -ForegroundColor Cyan
    winget install --exact --id JRSoftware.InnoSetup --accept-package-agreements --accept-source-agreements --disable-interactivity | Out-Null
    $iscc = Find-Iscc
    if (-not $iscc) { throw 'Inno Setup installed, but ISCC.exe not found' }
}
Write-Host "ISCC: $iscc" -ForegroundColor Green

Write-Host 'compiling dh-env setup...' -ForegroundColor Yellow
& $iscc (Join-Path $root 'installer.iss')
if ($LASTEXITCODE -ne 0) { throw "ISCC failed with exit code $LASTEXITCODE" }

$exe = Get-ChildItem (Join-Path $root 'dist') -Filter 'dh-env-*.exe' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
Write-Host ("`nDONE -> {0} ({1:N1} MB)`n" -f $exe.FullName, ($exe.Length / 1MB)) -ForegroundColor Green
