<#
.SYNOPSIS
    Pushes every .nupkg found in a directory to nuget.org.

.DESCRIPTION
    The FFmpeg packages are ~150 MB, but nuget.exe's default HTTP timeout for
    push is only 300 seconds. A slow or stalled upload therefore fails the whole
    workflow with "The HTTP request ... has timed out after 300000ms", even
    though the build and the pack succeeded.

    This script:
      * gives every upload its own, much longer timeout (-Timeout),
      * streams the package instead of buffering it in memory (-DisableBuffering),
      * retries failed uploads a few times,
      * treats "409 Conflict / package already exists" as success (-SkipDuplicate
        plus an explicit check), because a timed-out push may still have been
        committed server-side and re-running the scheduled job must not fail.

    The retry budget (3 attempts x 900 s) stays below the 1 hour lifetime of the
    temporary API key issued by NuGet trusted publishing.

.PARAMETER Path
    Directory that contains the .nupkg files, e.g.
    "FFmpeg/ffmpeg-master-latest-win64-gpl-shared".

.PARAMETER ApiKey
    nuget.org API key used for the push.

.EXAMPLE
    ./Build/Push-NuGetPackages.ps1 -Path "FFmpeg/ffmpeg-master-latest-win64-gpl-shared" -ApiKey $env:NUGET_API_KEY
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Path,

    [Parameter(Mandatory = $true)]
    [string]$ApiKey,

    [string]$Source = "https://api.nuget.org/v3/index.json",

    [ValidateRange(1, 10)]
    [int]$MaxAttempts = 3,

    [ValidateRange(1, 3600)]
    [int]$TimeoutSeconds = 900,

    [ValidateRange(0, 600)]
    [int]$RetryDelaySeconds = 30
)

# Do not turn native stderr output into terminating errors; failures are
# handled explicitly through $LASTEXITCODE below.
$ErrorActionPreference = "Continue"

$packages = @(Get-ChildItem -Path $Path -Filter "*.nupkg" -File -ErrorAction SilentlyContinue)
if ($packages.Count -eq 0) {
    throw "No .nupkg found in '$Path'"
}

foreach ($package in $packages) {
    $published = $false

    for ($attempt = 1; $attempt -le $MaxAttempts -and -not $published; $attempt++) {
        Write-Host "Pushing $($package.Name) (attempt $attempt/$MaxAttempts, timeout ${TimeoutSeconds}s)..."

        $output = & nuget push $package.FullName `
            -Source $Source `
            -ApiKey $ApiKey `
            -Timeout $TimeoutSeconds `
            -DisableBuffering `
            -SkipDuplicate `
            -NonInteractive 2>&1
        $exitCode = $LASTEXITCODE

        # nuget writes both progress and errors to these streams.
        $output | ForEach-Object { Write-Host $_ }

        if ($exitCode -eq 0) {
            Write-Host "Published $($package.Name)."
            $published = $true
            continue
        }

        if ($output -match "409|Conflict|already exists") {
            Write-Warning "$($package.Name) already exists on the feed; treating it as published."
            $published = $true
            continue
        }

        if ($attempt -lt $MaxAttempts) {
            Write-Warning "Push failed with exit code $exitCode. Retrying in ${RetryDelaySeconds}s..."
            Start-Sleep -Seconds $RetryDelaySeconds
        }
    }

    if (-not $published) {
        throw "nuget push failed for $($package.Name) after $MaxAttempts attempts."
    }
}

Write-Host "All packages in '$Path' have been published."
