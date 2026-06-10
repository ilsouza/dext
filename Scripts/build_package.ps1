# =============================================================================
# build_package.ps1 - Build Individual Dext Framework Packages
# =============================================================================
# Compiles a single framework package (or all packages) using MSBuild.
# Handles Delphi environment setup, output paths, and unit search paths
# exactly like build_framework.bat, but for individual packages.
#
# By default (no -Platform) the script builds BOTH Win32 and Win64. For Win64
# it injects a minimal Delphi library path so dcc stays under the 32k cmdline
# limit (MSB6002/MSB6003) and skips Win32-only design-time packages.
# Linux64 is NOT built: it needs an imported Linux SDK/sysroot (PAServer) that
# a build script cannot provision - build Linux64 from the IDE.
#
# USAGE:
#   .\build_package.ps1 Dext.Core               # one package, Win32 + Win64
#   .\build_package.ps1 -All                    # all packages, Win32 + Win64
#   .\build_package.ps1 -All -Platform Win64    # restrict to a single platform
#   .\build_package.ps1 Dext.EF.Core -Config Release
#   .\build_package.ps1 -All -Clean             # clean each platform first
#
# =============================================================================

param(
    [Parameter(Position=0)]
    [string]$PackageName = "",

    [string]$Config = "Debug",
    [string]$Platform = "Win32",
    [string]$DelphiVersion = "",
    [switch]$All,
    [switch]$Clean,
    [switch]$VerboseOutput
)

# =============================================================================
# CONSTANTS
# =============================================================================

# Build order matches DextFramework.groupproj (authoritative dependency order)
$BuildOrder = @(
    "Dext.Core",
    "Dext.AST",
    "Dext.EF.Core",
    "Dext.EF.Components",
    "Dext.Web.Core",
    "Dext.Net",
    "Dext.Testing",
    "Dext.AI",
    "Dext.Web.Hubs",
    "Dext.Events",
    "Dext.Hosting",
    "Dext.UI",
    "Dext.EF.Design"
)

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DextRoot  = Split-Path -Parent $ScriptDir
$SourcesDir = Join-Path $DextRoot "Sources"

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================
function Write-Info($Message)    { Write-Host $Message -ForegroundColor Cyan }
function Write-Success($Message) { Write-Host $Message -ForegroundColor Green }
function Write-Warn($Message)    { Write-Host $Message -ForegroundColor Yellow }
function Write-Err($Message)     { Write-Host $Message -ForegroundColor Red }
function Write-Detail($Message)  { Write-Host $Message -ForegroundColor Gray }

# =============================================================================
# Get-LatestDelphiVersion - Auto-detect from registry
# =============================================================================
function Get-LatestDelphiVersion {
    $RegistryPaths = @(
        "HKLM:\SOFTWARE\Embarcadero\BDS",
        "HKLM:\SOFTWARE\WOW6432Node\Embarcadero\BDS"
    )

    $FoundVersions = @()

    foreach ($RegPath in $RegistryPaths) {
        if (Test-Path $RegPath) {
            try {
                $BDSKeys = Get-ChildItem -Path $RegPath -ErrorAction SilentlyContinue
                foreach ($Key in $BDSKeys) {
                    $VersionName = $Key.PSChildName
                    if ($VersionName -match '^\d+\.\d+$') {
                        try {
                            $RootDir = Get-ItemProperty -Path $Key.PSPath -Name "RootDir" -ErrorAction SilentlyContinue
                            if ($RootDir -and $RootDir.RootDir -and (Test-Path $RootDir.RootDir)) {
                                $FoundVersions += [PSCustomObject]@{
                                    Version = $VersionName
                                    RootDir = $RootDir.RootDir
                                }
                            }
                        } catch { }
                    }
                }
            } catch { }
        }
    }

    if ($FoundVersions.Count -eq 0) { return $null }

    return ($FoundVersions | Sort-Object { [Version]$_.Version } -Descending)[0]
}

# =============================================================================
# Initialize-DelphiEnvironment - Load rsvars.bat and find MSBuild
# =============================================================================
function Initialize-DelphiEnvironment {
    param([string]$Version)

    . "$ScriptDir\set_env.ps1" -DelphiVersion $Version -Platform $Platform -Config $Config
    
    return [PSCustomObject]@{
        Version    = $env:PRODUCT_VERSION
        DelphiPath = $env:BDS
    }
}

# =============================================================================
# Get-OutputPath - Calculate output directory (matches build_framework.bat)
# =============================================================================
function Get-OutputPath {
    param(
        [string]$ProductVersion,
        [string]$Platform,
        [string]$Config
    )

    # Output path format: $(dext)\Output\$(ProductVersion)_$(Platform)_$(Config)
    $OutputDir = Join-Path $DextRoot "Output\${ProductVersion}_${Platform}_${Config}"

    if (-not (Test-Path $OutputDir)) {
        New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
    }

    return $OutputDir
}

# =============================================================================
# Resolve-PackagePath - Find the .dproj file for a package name
# =============================================================================
function Resolve-PackagePath {
    param([string]$Name)

    # Try direct match in Sources directory
    $DprojFile = Join-Path $SourcesDir "$Name.dproj"
    if (Test-Path $DprojFile) { return $DprojFile }

    # Try Apps subdirectories (DextTool, DextSidecar, etc.)
    $AppsDir = Join-Path $DextRoot "Apps"
    $found = Get-ChildItem -Path $AppsDir -Recurse -Filter "$Name.dproj" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { return $found.FullName }

    # Try Tests subdirectories
    $TestsDir = Join-Path $DextRoot "Tests"
    $found = Get-ChildItem -Path $TestsDir -Recurse -Filter "$Name.dproj" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { return $found.FullName }

    return $null
}

# =============================================================================
# Build-Package - Build a single package
# =============================================================================
function Build-Package {
    param(
        [string]$Name,
        [string]$OutputPath,
        [string]$Config,
        [string]$Platform,
        [bool]$Verbose
    )

    $DprojPath = Resolve-PackagePath -Name $Name
    if (-not $DprojPath) {
        Write-Err "Package not found: $Name"
        Write-Err "Searched in: $SourcesDir"
        return $false
    }

    Write-Warn "Building $Name..."
    Write-Detail "  Project: $DprojPath"

    # NOTE: do NOT wrap /p: values in embedded quotes (MSBuild takes them
    # literally -> MSB3191 "Illegal characters in path"). PowerShell quotes
    # each array element automatically when needed.
    # NOTE: do NOT override DCC_UnitSearchPath. Each .dproj already includes
    # the versioned Output dir (and, for Dext.AST, the DelphiAST/SimpleParser
    # source folders) in its own search path; overriding it would drop those
    # and break Dext.AST with F1026 'SimpleParser.inc'.
    $MSBuildArgs = @(
        $DprojPath,
        "/t:Build",
        "/p:Configuration=$Config",
        "/p:Platform=$Platform",
        "/p:DCC_DcuOutput=$OutputPath",
        "/p:DCC_DcpOutput=$OutputPath",
        "/p:DCC_BplOutput=$OutputPath",
        "/p:DCC_OutputNeverBuildDcps=false",
        "/nologo"
    )

    # Win64 CLI builds blow past dcc's 32k command-line limit (MSB6002/MSB6003)
    # because the Delphi targets inject the huge global IDE library path. Dext has
    # no third-party deps, so override the library path with a MINIMAL one (just the
    # platform RTL/FireDAC/VCL precompiled libs); required Dext .dcp/.dcu are found
    # via each .dproj's own search path + the versioned Output dir. /p: values are
    # literal -> use 8.3 short paths to avoid spaces, escape ';' as %3B.
    if ($Platform -eq "Win64") {
        $fso = New-Object -ComObject Scripting.FileSystemObject
        $MinParts = @()
        foreach ($sub in @("release", "debug")) {
            $LibDir = Join-Path $env:BDS "lib\$Platform\$sub"
            if (Test-Path $LibDir) { $MinParts += $fso.GetFolder($LibDir).ShortPath }
        }
        $MinLib = ($MinParts -join ';') -replace ';', '%3B'
        $MSBuildArgs += "/p:DelphiLibraryPath=$MinLib"
        $MSBuildArgs += "/p:DelphiBrowsingPath=$MinLib"
        $MSBuildArgs += "/p:DelphiDebugDCUPath=$MinLib"
    }

    if ($Verbose) {
        $MSBuildArgs += "/v:normal"
    } else {
        $MSBuildArgs += "/v:minimal"
    }

    $BuildOutput = & msbuild @MSBuildArgs 2>&1
    $BuildExitCode = $LASTEXITCODE

    # Show output
    $BuildOutput | ForEach-Object { Write-Host $_ }

    if ($BuildExitCode -eq 0) {
        Write-Success "  $Name - OK"
        Write-Host ""
        return $true
    } else {
        Write-Err "  $Name - FAILED (exit code: $BuildExitCode)"
        Write-Host ""
        return $false
    }
}

# =============================================================================
# MAIN EXECUTION
# =============================================================================
try {
    # Validate parameters
    if (-not $All -and [string]::IsNullOrEmpty($PackageName)) {
        Write-Info "Usage: .\build_package.ps1 <PackageName> [-Config Debug|Release] [-Platform Win32|Win64] [-Clean] [-All]"
        Write-Host ""
        Write-Info "By default (no -Platform) the script builds BOTH Win32 and Win64."
        Write-Info "Pass -Platform to restrict to a single platform."
        Write-Host ""
        Write-Info "Available packages:"
        foreach ($pkg in $BuildOrder) {
            Write-Detail "  $pkg"
        }
        Write-Host ""
        Write-Info "Examples:"
        Write-Detail "  .\build_package.ps1 -All                 # all packages, Win32 + Win64"
        Write-Detail "  .\build_package.ps1 -All -Platform Win64 # all packages, Win64 only"
        Write-Detail "  .\build_package.ps1 Dext.Core            # one package, Win32 + Win64"
        Write-Detail "  .\build_package.ps1 -All -Clean"
        exit 0
    }

    Write-Host ""
    Write-Host ("=" * 60) -ForegroundColor DarkGray
    Write-Info "Dext Framework Package Builder"
    Write-Host ("=" * 60) -ForegroundColor DarkGray
    Write-Host ""

    # 1. Initialize Delphi environment (sources rsvars -> $env:BDS, msbuild, ProductVersion).
    #    Platform-independent for our needs, so a single call covers every target platform.
    Write-Info "Initializing Delphi environment..."
    $DelphiEnv = Initialize-DelphiEnvironment -Version $DelphiVersion

    # 2. Resolve target platforms.
    #    Default (no explicit -Platform): build Win32 AND Win64 in one shot.
    #    An explicit -Platform restricts the run to that single platform.
    #    NOTE: Linux64 is intentionally NOT a default target - it requires an imported
    #    Linux SDK/sysroot (PAServer), which cannot be provisioned from a build script.
    if ($PSBoundParameters.ContainsKey('Platform')) {
        $TargetPlatforms = @($Platform)
    } else {
        $TargetPlatforms = @("Win32", "Win64")
    }
    Write-Detail "  Platforms: $($TargetPlatforms -join ', ')"
    Write-Host ""

    # Packages that cannot target anything but Win32 (design-time: designide/ToolsAPI/VCL).
    $Win32OnlyPackages = @("Dext.EF.Design")

    $Stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $PlatformResults = @()   # one record per platform: Platform, Success, Total, Failed[]

    foreach ($plat in $TargetPlatforms) {
        Write-Host ("-" * 60) -ForegroundColor DarkGray
        Write-Info "Platform: $plat"
        Write-Host ("-" * 60) -ForegroundColor DarkGray

        # 2a. Output path for this platform
        $OutputPath = Get-OutputPath -ProductVersion $DelphiEnv.Version -Platform $plat -Config $Config
        Write-Detail "  Output: $OutputPath"
        Write-Host ""

        # 2b. Clean if requested
        if ($Clean) {
            Write-Warn "Cleaning output directory..."
            Remove-Item "$OutputPath\*.dcu" -ErrorAction SilentlyContinue
            Remove-Item "$OutputPath\*.bpl" -ErrorAction SilentlyContinue
            Remove-Item "$OutputPath\*.dcp" -ErrorAction SilentlyContinue
            Write-Success "  Clean complete"
            Write-Host ""
        }

        # 2c. Determine what to build (drop Win32-only packages on other platforms)
        if ($All) {
            $PackagesToBuild = $BuildOrder
        } else {
            $PackagesToBuild = @($PackageName)
        }
        if ($plat -ne "Win32") {
            $skipped = $PackagesToBuild | Where-Object { $Win32OnlyPackages -contains $_ }
            if ($skipped) {
                Write-Warn "  Skipping Win32-only package(s) on ${plat}: $($skipped -join ', ')"
                Write-Host ""
                $PackagesToBuild = $PackagesToBuild | Where-Object { $Win32OnlyPackages -notcontains $_ }
            }
        }

        # 2d. Build this platform's package set
        $SuccessCount = 0
        $FailedPackages = @()
        foreach ($pkg in $PackagesToBuild) {
            $result = Build-Package -Name $pkg -OutputPath $OutputPath -Config $Config -Platform $plat -Verbose $VerboseOutput
            if ($result) {
                $SuccessCount++
            } else {
                $FailedPackages += $pkg
                if ($All) {
                    Write-Err "Build chain stopped at $pkg on $plat (dependency order)"
                    break
                }
            }
        }

        $PlatformResults += [PSCustomObject]@{
            Platform = $plat
            Success  = $SuccessCount
            Total    = $PackagesToBuild.Count
            Failed   = $FailedPackages
            Output   = $OutputPath
        }
    }

    $Stopwatch.Stop()

    # 3. Summary
    Write-Host ""
    Write-Host ("=" * 60) -ForegroundColor DarkGray
    Write-Info "Build Summary"
    Write-Host ("=" * 60) -ForegroundColor DarkGray
    $AnyFailed = $false
    foreach ($r in $PlatformResults) {
        Write-Detail "  [$($r.Platform)] $($r.Success)/$($r.Total) succeeded  ->  $($r.Output)"
        if ($r.Failed.Count -gt 0) {
            Write-Err   "           Failed: $($r.Failed -join ', ')"
            $AnyFailed = $true
        }
    }
    Write-Detail "  Time: $([math]::Round($Stopwatch.Elapsed.TotalSeconds, 1))s"

    if ($AnyFailed) {
        Write-Host ""
        Write-Err "BUILD FAILED"
        Write-Host ("=" * 60) -ForegroundColor DarkGray
        exit 1
    } else {
        Write-Host ""
        Write-Success "BUILD SUCCESSFUL"
        Write-Host ("=" * 60) -ForegroundColor DarkGray
        exit 0
    }
}
catch {
    Write-Err "Unexpected error: $($_.Exception.Message)"
    Write-Err "Stack trace: $($_.ScriptStackTrace)"
    exit 1
}
