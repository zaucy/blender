<#
.SYNOPSIS
    Packages the built Blender fork as a portable Windows x64 archive
    and optionally publishes it to GitHub Releases.

.EXAMPLE
    # Build local portable zip + sha256 + manifest:
    .\build_files\windows\package_portable.ps1

.EXAMPLE
    # Package and publish to GitHub Releases on zaucy/blender (pushing branch first if needed):
    .\build_files\windows\package_portable.ps1 -Publish -PushBranch
#>
[CmdletBinding()]
param(
    [string]$BuildDir = "",
    [string]$OutDir = "",
    [string]$Config = "Release",
    [string]$Repo = "zaucy/blender",
    [string]$Tag = "",
    [string]$WriteManifest = "",
    [switch]$IncludePdb,
    [switch]$BuildFirst,
    [int]$Jobs = 2,
    [switch]$SkipVerify,
    [switch]$KeepStaging,
    [switch]$Publish,
    [switch]$PushBranch
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function Find-Tool {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string[]]$Fallbacks = @()
    )
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }
    foreach ($candidate in $Fallbacks) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) {
            return $candidate
        }
    }
    throw "Required tool '$Name' was not found on PATH or known locations."
}

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
if (-not $BuildDir) {
    $BuildDir = Join-Path $RepoRoot "out\build_windows_x64_vc18_Release"
}
if (-not $OutDir) {
    $OutDir = Join-Path $RepoRoot "out\dist"
}

if ($BuildFirst) {
    Write-Host "Building Blender first via make.bat jobs $Jobs..."
    Push-Location $RepoRoot
    try {
        & cmd.exe /c "call make.bat jobs $Jobs"
        if ($LASTEXITCODE -ne 0) {
            throw "make.bat jobs $Jobs failed with exit code $LASTEXITCODE"
        }
    }
    finally {
        Pop-Location
    }
}

if (-not (Test-Path -LiteralPath $BuildDir)) {
    throw "Build directory not found: $BuildDir"
}

# Parse version from BKE_blender_version.h
$VersionHeader = Join-Path $RepoRoot "source\blender\blenkernel\BKE_blender_version.h"
if (-not (Test-Path -LiteralPath $VersionHeader)) {
    throw "Version header not found: $VersionHeader"
}
$HeaderText = Get-Content -LiteralPath $VersionHeader -Raw
if ($HeaderText -notmatch '#define\s+BLENDER_VERSION\s+(\d+)') {
    throw "Could not parse BLENDER_VERSION from $VersionHeader"
}
$PackedVersion = [int]$Matches[1]
$Major = [math]::Floor($PackedVersion / 100)
$Minor = $PackedVersion % 100
if ($HeaderText -notmatch '#define\s+BLENDER_VERSION_PATCH\s+(\d+)') {
    throw "Could not parse BLENDER_VERSION_PATCH from $VersionHeader"
}
$Patch = [int]$Matches[1]
$Version = "$Major.$Minor.$Patch"

if (-not $Tag) {
    $Tag = "v$Version-viewport-res"
}

$GitHash = (git -C $RepoRoot rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or -not $GitHash) {
    throw "Failed to determine git commit hash in $RepoRoot"
}
$GitBranch = (git -C $RepoRoot rev-parse --abbrev-ref HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or -not $GitBranch) {
    $GitBranch = "detached"
}

$BuiltUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")

$CmakeExe = Find-Tool -Name "cmake.exe" -Fallbacks @("C:\Program Files\CMake\bin\cmake.exe")
$TarExe = Find-Tool -Name "tar.exe" -Fallbacks @("$env:SystemRoot\System32\tar.exe")

$PackageName = "blender-$Version-windows-x64"
$StageParent = Join-Path $OutDir "staging"
$StageDir = Join-Path $StageParent $PackageName
$ZipPath = Join-Path $OutDir "$PackageName.zip"
$ShaPath = "$ZipPath.sha256"
$ManifestPath = Join-Path $OutDir "blender-release-manifest.json"

Write-Host "Packaging Blender $Version ($Tag) from $BuildDir ($Config)..."
Write-Host "  Git commit : $GitHash ($GitBranch)"
Write-Host "  Output zip : $ZipPath"

New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
if (Test-Path -LiteralPath $StageParent) {
    Remove-Item -LiteralPath $StageParent -Recurse -Force
}
New-Item -ItemType Directory -Path $StageDir -Force | Out-Null

# Stage a clean portable install via CMake
& $CmakeExe --install $BuildDir --config $Config --prefix $StageDir
if ($LASTEXITCODE -ne 0) {
    throw "cmake --install failed with exit code $LASTEXITCODE"
}

$StagedExe = Join-Path $StageDir "blender.exe"
if (-not (Test-Path -LiteralPath $StagedExe)) {
    throw "Expected executable missing after staging: $StagedExe"
}

# Strip debug symbols and top-level linker artifacts unless requested
if (-not $IncludePdb) {
    Write-Host "Stripping *.pdb and top-level *.lib/*.exp from staged package..."
    Get-ChildItem -LiteralPath $StageDir -Filter "*.pdb" -Recurse -File | Remove-Item -Force
    Get-ChildItem -LiteralPath $StageDir -File | Where-Object { $_.Extension -in @(".lib", ".exp") } | Remove-Item -Force
}

# Embed build metadata marker for runtime feature detection
$Features = @("preview_pixel_size_render")
$MarkerObj = [ordered]@{
    repo       = $Repo
    version    = $Version
    major      = [int]$Major
    minor      = [int]$Minor
    patch      = [int]$Patch
    tag        = $Tag
    git_hash   = $GitHash
    git_branch = $GitBranch
    platform   = "windows-x64"
    features   = $Features
    built_utc  = $BuiltUtc
}
$MarkerJson = ($MarkerObj | ConvertTo-Json -Depth 5) + "`n"
Write-Utf8NoBom -Path (Join-Path $StageDir "blender-build.json") -Content $MarkerJson

# Self-test the staged portable binary directly
if (-not $SkipVerify) {
    Write-Host "Running portable self-test on staged blender.exe..."
    $PyExpr = "import bpy; assert bpy.app.version == ($Major, $Minor, $Patch), bpy.app.version; s = bpy.context.scene; s.render.preview_pixel_size = 'RENDER'; assert s.render.preview_pixel_size == 'RENDER'; assert hasattr(bpy.types, 'VIEW3D_PT_shading_performance'); print('PORTABLE_VERIFY_OK')"
    $VerifyOutput = & $StagedExe -b --factory-startup --python-expr $PyExpr 2>&1
    if ($LASTEXITCODE -ne 0) {
        $VerifyOutput | ForEach-Object { Write-Host $_ }
        throw "Portable self-test failed with exit code $LASTEXITCODE"
    }
    if (-not (($VerifyOutput -join "`n") -match "PORTABLE_VERIFY_OK")) {
        $VerifyOutput | ForEach-Object { Write-Host $_ }
        throw "Portable self-test did not report PORTABLE_VERIFY_OK"
    }
    Write-Host "  PORTABLE_VERIFY_OK"
}

# Create portable zip archive
if (Test-Path -LiteralPath $ZipPath) {
    Remove-Item -LiteralPath $ZipPath -Force
}
Write-Host "Compressing archive with bsdtar..."
& $TarExe -a -c -f $ZipPath -C $StageParent $PackageName
if ($LASTEXITCODE -ne 0) {
    throw "tar.exe archive creation failed with exit code $LASTEXITCODE"
}

$Sha256 = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
$SizeBytes = (Get-Item -LiteralPath $ZipPath).Length
$SizeMB = [math]::Round($SizeBytes / 1MB, 1)
$Filename = Split-Path -Leaf $ZipPath
$DownloadUrl = "https://github.com/$Repo/releases/download/$Tag/$Filename"

Write-Utf8NoBom -Path $ShaPath -Content "$Sha256  $Filename`n"

$ManifestObj = [ordered]@{
    repo       = $Repo
    tag        = $Tag
    version    = $Version
    git_hash   = $GitHash
    git_branch = $GitBranch
    built_utc  = $BuiltUtc
    features   = $Features
    assets     = [ordered]@{
        "windows-x64" = [ordered]@{
            filename   = $Filename
            url        = $DownloadUrl
            sha256     = $Sha256
            size_bytes = $SizeBytes
        }
    }
}
$ManifestJson = ($ManifestObj | ConvertTo-Json -Depth 6) + "`n"
Write-Utf8NoBom -Path $ManifestPath -Content $ManifestJson

if ($WriteManifest) {
    Write-Utf8NoBom -Path $WriteManifest -Content $ManifestJson
    Write-Host "Wrote manifest copy: $WriteManifest"
}

if (-not $KeepStaging) {
    Remove-Item -LiteralPath $StageParent -Recurse -Force
}

if ($Publish) {
    $GhExe = Find-Tool -Name "gh.exe"
    & $GhExe auth status | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "GitHub CLI is not authenticated. Run 'gh auth login' first."
    }

    $OnFork = git -C $RepoRoot branch -r --contains $GitHash 2>$null | Select-String "fork/"
    if (-not $OnFork) {
        if ($PushBranch) {
            Write-Host "Pushing branch '$GitBranch' to remote 'fork' (with --no-verify)..."
            & git -C $RepoRoot push --no-verify fork "HEAD:$GitBranch"
            if ($LASTEXITCODE -ne 0) {
                throw "git push --no-verify fork HEAD:$GitBranch failed with exit code $LASTEXITCODE"
            }
        }
        else {
            throw "Commit $GitHash is not yet on remote 'fork'. Push with 'git push --no-verify -u fork $GitBranch' or re-run with -PushBranch."
        }
    }

    & $GhExe release view $Tag --repo $Repo | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "Release '$Tag' already exists on $Repo; uploading assets with --clobber..."
        & $GhExe release upload $Tag $ZipPath $ShaPath $ManifestPath --repo $Repo --clobber
        if ($LASTEXITCODE -ne 0) {
            throw "gh release upload failed with exit code $LASTEXITCODE"
        }
    }
    else {
        $Notes = @"
Portable Windows x64 build of Blender **$Version** from ``$Repo`` (branch ``$GitBranch``, commit ``$($GitHash.Substring(0, 12))``).

Includes:
- ``preview_pixel_size = 'RENDER'`` (1:1 camera-matched viewport preview in Cycles & EEVEE)
- ``VIEW3D_PT_shading_performance`` popover & expanded EEVEE Viewport panel

SHA256 (``$Filename``):
``````
$Sha256
``````
"@
        Write-Host "Creating GitHub Release '$Tag' on $Repo..."
        & $GhExe release create $Tag $ZipPath $ShaPath $ManifestPath --repo $Repo --target $GitHash --title "Blender $Version (viewport render resolution)" --notes $Notes
        if ($LASTEXITCODE -ne 0) {
            throw "gh release create failed with exit code $LASTEXITCODE"
        }
    }
    Write-Host "Published release: https://github.com/$Repo/releases/tag/$Tag"
}

Write-Host ""
Write-Host "=== Package Summary ==="
Write-Host "  Archive  : $ZipPath ($SizeMB MB)"
Write-Host "  SHA256   : $Sha256"
Write-Host "  Manifest : $ManifestPath"
Write-Host "  Tag      : $Tag"
Write-Host "  URL      : $DownloadUrl"
if (-not $Publish) {
    Write-Host ""
    Write-Host "To publish to GitHub Releases later:"
    Write-Host "  .\build_files\windows\package_portable.ps1 -Publish -PushBranch"
}
