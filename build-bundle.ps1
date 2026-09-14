#requires -Version 5.1
<#
.SYNOPSIS
    Prepare the payload: download every material from its official URL and verify SHA-256.

.DESCRIPTION
    No local source paths involved. Already-present files whose SHA-256 matches the
    value pinned in config/defaults.json are skipped, so this is safe to re-run.

.EXAMPLE
    .\build-bundle.ps1            # download only what is missing/outdated
    .\build-bundle.ps1 -Force     # re-download everything
#>
[CmdletBinding()]
param([switch]$Force)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfg = Join-Path $root 'config\defaults.json'
$payload = Join-Path $root 'payload'

if (-not (Test-Path $cfg)) { throw "missing $cfg" }
$defaults = Get-Content -LiteralPath $cfg -Raw -Encoding UTF8 | ConvertFrom-Json
New-Item -ItemType Directory -Force -Path $payload | Out-Null

function Get-Sha256Of {
    param([string]$Path)
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Get-Material {
    param([string]$Url, [string]$Dest, [string]$Sha256, [string]$Label)

    if ((-not $Force) -and (Test-Path -LiteralPath $Dest)) {
        if ((Get-Sha256Of $Dest) -eq $Sha256.ToUpper()) {
            Write-Host "up to date: $Label" -ForegroundColor DarkGray
            return $true
        }
    }

    $tmp = "$Dest.download"
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    Write-Host "downloading: $Label" -ForegroundColor Yellow
    Write-Host "  $Url" -ForegroundColor DarkGray

    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $ProgressPreference = 'SilentlyContinue'          # 关闭进度条可显著提速
        Invoke-WebRequest -Uri $Url -OutFile $tmp -UseBasicParsing
        $sw.Stop()
    }
    catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        Write-Host "  download failed: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }

    $hash = Get-Sha256Of $tmp
    if ($hash -ne $Sha256.ToUpper()) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        Write-Host '  HASH MISMATCH' -ForegroundColor Red
        Write-Host "    expected $($Sha256.ToUpper())"
        Write-Host "    actual   $hash"
        return $false
    }

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Dest) | Out-Null
    Move-Item -LiteralPath $tmp -Destination $Dest -Force
    Write-Host ("  ok  {0:N1} MB  {1:N0}s" -f ((Get-Item $Dest).Length / 1MB), $sw.Elapsed.TotalSeconds) -ForegroundColor Green
    return $true
}

$failed = 0
foreach ($m in $defaults.materials.files) {
    if (-not (Get-Material -Url $m.url -Dest (Join-Path $payload $m.file) -Sha256 $m.sha256 -Label $m.file)) { $failed++ }
}
if ($defaults.dotnet -and $defaults.dotnet.packages) {
    foreach ($p in $defaults.dotnet.packages) {
        $dest = Join-Path (Join-Path $payload 'dotnet') $p.file
        if (-not (Get-Material -Url $p.url -Dest $dest -Sha256 $p.sha256 -Label $p.label)) { $failed++ }
    }
}

if ($failed -gt 0) { Write-Host "`n$failed material(s) failed" -ForegroundColor Red; exit 1 }
$size = (Get-ChildItem $payload -Recurse -File | Measure-Object Length -Sum).Sum / 1MB
Write-Host ("`npayload ready: {0:N1} MB in {1}" -f $size, $payload) -ForegroundColor Green
