#Requires -Version 7.0
param([string]$Zig = 'zig')
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$savedCache = $env:ZIG_GLOBAL_CACHE_DIR
Push-Location $root
try {
    $version = & $Zig version
    if ($LASTEXITCODE -ne 0 -or $version -notmatch '^0\.17\.[1-9]\d*$') { throw 'Dependency preparation requires Zig 0.17.1 or a newer 0.17 patch release.' }
    $cache = Join-Path $root '.zig-cache\dependency-fetch'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $cache 'tmp'), (Join-Path $root '.zig-cache\tmp')
    # Zig 0.17 removed the --global-cache-dir build flag.
    $env:ZIG_GLOBAL_CACHE_DIR = $cache
    & $Zig build --fetch=all
    if ($LASTEXITCODE -ne 0) { throw 'Dependency fetch failed.' }
    Write-Host 'Pinned dependencies are ready; no local patches are required.'
} finally {
    $env:ZIG_GLOBAL_CACHE_DIR = $savedCache
    Pop-Location
}
