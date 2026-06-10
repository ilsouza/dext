# Dext Output Cleanup Script
# This script handles cleaning up bad build artifacts to resolve DCU staleness.
#
# By default it only purges the repo's Output\ dirs and stray transient files,
# which is IDE-safe. Pass -DeepClean to ALSO remove the Dext.*.dcp/.bpl from the
# BDS common dirs -- needed for E2225/F2051 staleness, but it deletes the
# IDE-registered design-time package (Dext.EF.Design.bpl), so afterwards you MUST
# run build_all.ps1 to regenerate the common dirs before reopening the IDE.
param(
    [switch]$DeepClean
)

$PSScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Definition
$DextRoot = Split-Path -Parent $PSScriptRoot

Write-Host "`n[CLEAN] Purging all output directories..." -ForegroundColor Yellow

$OutputDirs = Get-ChildItem -Path $DextRoot -Directory -Filter "Output" -Recurse
# The repo-root Output\ is where the framework artifacts actually land
# (Output\<ver>_<plat>_<cfg>); leftover .dcp/.bpl there cause E2225 staleness.
$RootOutput = Get-Item -Path (Join-Path $DextRoot "Output") -ErrorAction SilentlyContinue
if ($RootOutput) { $OutputDirs = @($RootOutput) + @($OutputDirs) }
foreach ($dir in $OutputDirs) {
    # Check if this is a framework output directory
    if ($dir.FullName -eq (Join-Path $DextRoot "Output") -or $dir.FullName -match "Sources\\Output" -or $dir.FullName -match "Examples\\Output" -or $dir.FullName -match "Tests\\Output") {
        Write-Host "  Clearing: $($dir.FullName)" -ForegroundColor Gray
        Remove-Item -Path $dir.FullName -Recurse -Force -ErrorAction SilentlyContinue | Out-Null
        New-Item -ItemType Directory -Path $dir.FullName -Force | Out-Null
    }
}

# Clean all DCU and other transient files in project directories
Write-Host "`n[CLEAN] Removing transient files (*.dcu, *.identcache, *.stat, *.~*)..." -ForegroundColor Yellow
$Extensions = @("*.dcu", "*.identcache", "*.stat", "*.~*")
foreach ($ext in $Extensions) {
    Get-ChildItem -Path $DextRoot -Include $ext -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Host "  Deleting: $($_.FullName)" -ForegroundColor Gray
        Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue
    }
}

# Clean stale Dext.*.dcp / Dext.*.bpl from the BDS common dirs (opt-in).
# build_all.ps1 deposits compiled DCP/BPL into the BDS common Dcp/Bpl folders;
# leftovers there (compiled against a different RTL/version) cause E2225 /
# F2051 staleness errors on the next build. But removing them also deletes the
# IDE-registered design-time package -> only do it on explicit -DeepClean.
if ($DeepClean) {
    Write-Host "`n[CLEAN] (DeepClean) Removing stale Dext.* artifacts from BDS common dirs..." -ForegroundColor Yellow
    $BDSStudioRoot = Join-Path $env:PUBLIC "Documents\Embarcadero\Studio"
    if (Test-Path $BDSStudioRoot) {
        Get-ChildItem -Path $BDSStudioRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            foreach ($sub in @("Dcp", "Bpl")) {
                $target = Join-Path $_.FullName $sub
                if (Test-Path $target) {
                    Get-ChildItem -Path $target -Recurse -File -Include "Dext.*.dcp", "Dext.*.bpl" -ErrorAction SilentlyContinue | ForEach-Object {
                        Write-Host "  Deleting: $($_.FullName)" -ForegroundColor Gray
                        Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        }
    }
    Write-Host "`n  DeepClean removed the IDE design-time packages from the BDS common dir." -ForegroundColor Yellow
    Write-Host "  Run build_all.ps1 to regenerate them before reopening the IDE." -ForegroundColor Yellow
}

Write-Host "`nCLEAN COMPLETE" -ForegroundColor Green
exit 0
