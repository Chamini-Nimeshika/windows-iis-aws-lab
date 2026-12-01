<#
.SYNOPSIS
    Deploys one version of the LabApp to IIS, checks it is healthy, and rolls back automatically if not.

.DESCRIPTION
    1. Download releases/<Version>/app-<Version>.zip from the artifact bucket (using the server's IAM role)
    2. Extract it into its own folder: C:\sites\lab\releases\<Version>
    3. Remember which folder the site uses now (for rollback)
    4. Point the site at the new folder and restart the app pool
    5. Health check: /health must return 200 and /version must return <Version>
    6. If the check fails: point the site back at the old folder, restart, exit 1
    7. Keep only the newest releases on disk

    Idempotent: deploying the version that is already live just re-checks health and exits 0.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File C:\scripts\Deploy-App.ps1 -Version manual-1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Version,                                # e.g. manual-1 today, the Git commit SHA from Monday

    [string]$Bucket,      
    [string]$Region       = 'ap-south-1',
    [string]$SiteName     = 'LabSite',
    [string]$AppPoolName  = 'LabAppPool',
    [string]$SiteRoot     = 'C:\sites\lab',
    [int]$HealthTimeoutSec = 60,                     # how long to wait for the app to become healthy
    [int]$KeepReleases     = 5                       # how many release folders to keep on disk
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
Import-Module WebAdministration

function Write-Step([string]$Message) { Write-Output "`n==> $Message" }

# Returns $true when /health is 200 AND /version shows the expected version.
# Retries until the timeout because the first request after a restart starts the app (cold start).
function Test-AppHealthy([string]$ExpectedVersion, [int]$TimeoutSec) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $health  = Invoke-WebRequest -Uri 'http://localhost/health'  -UseBasicParsing -TimeoutSec 5
            $version = Invoke-WebRequest -Uri 'http://localhost/version' -UseBasicParsing -TimeoutSec 5
            if ($health.StatusCode -eq 200 -and $version.Content.Trim() -eq $ExpectedVersion) {
                return $true
            }
            Write-Information "  not ready yet (health=$($health.StatusCode), version='$($version.Content.Trim())')" -InformationAction Continue
        } catch {
            # Invoke-WebRequest throws on 5xx errors, e.g. 500.30 when the app fails to start.
            Write-Information "  not ready yet ($($_.Exception.Message))" -InformationAction Continue
        }
        Start-Sleep -Seconds 3
    }
    return $false
}

function Invoke-AppPoolRestart([string]$Name) {
    # Restart-WebAppPool fails on a stopped pool, so start it instead in that case.
    # (Named Invoke-... because "Restart-" functions must support -WhatIf to pass PSScriptAnalyzer.)
    if ((Get-WebAppPoolState -Name $Name).Value -eq 'Started') { Restart-WebAppPool -Name $Name }
    else { Start-WebAppPool -Name $Name }
}

$releaseDir = Join-Path "$SiteRoot\releases" $Version
$sitePath   = "IIS:\Sites\$SiteName"
$previous   = (Get-ItemProperty $sitePath).physicalPath

# ---------------------------------------------------------------------------
Write-Step "0. Already live?"
if ($previous -eq $releaseDir) {
    Write-Output "$Version is already the live release. Re-checking health only."
    if (Test-AppHealthy -ExpectedVersion $Version -TimeoutSec $HealthTimeoutSec) { Write-Output 'Healthy.'; exit 0 }
    throw "$Version is live but NOT healthy. Investigate (event logs, stdout log)."
}

# ---------------------------------------------------------------------------
Write-Step "1. Download release $Version from s3://$Bucket"
if (-not (Get-Command Read-S3Object -ErrorAction SilentlyContinue)) {
    throw 'Read-S3Object not found: AWS Tools for PowerShell are missing on this server.'
}
$zip = Join-Path $env:TEMP "app-$Version.zip"
# No access keys: the AWS Tools pick up temporary credentials from the instance's IAM role automatically.
Read-S3Object -BucketName $Bucket -Key "releases/$Version/app-$Version.zip" -File $zip -Region $Region | Out-Null
Write-Output "Downloaded to $zip"

# ---------------------------------------------------------------------------
Write-Step "2. Extract to $releaseDir"
# A fresh folder per version: the running app's files are never overwritten (they may be locked).
if (Test-Path $releaseDir) { Remove-Item -Path $releaseDir -Recurse -Force }   # not live (checked above), safe to replace
Expand-Archive -Path $zip -DestinationPath $releaseDir -Force
if (-not (Test-Path "$releaseDir\web.config")) {
    throw "web.config missing in $releaseDir. Was the zip made from the CONTENTS of the publish folder?"
}
# Permissions: inherited from C:\sites\lab, so the app pool can already read it.

# ---------------------------------------------------------------------------
Write-Step "3. Switch $SiteName from '$previous' to '$releaseDir'"
Set-ItemProperty $sitePath -Name physicalPath -Value $releaseDir
Invoke-AppPoolRestart $AppPoolName

# ---------------------------------------------------------------------------
Write-Step "4. Health check (up to $HealthTimeoutSec s)"
if (Test-AppHealthy -ExpectedVersion $Version -TimeoutSec $HealthTimeoutSec) {
    Write-Output "SUCCESS: $Version is live and healthy."
} else {
    Write-Output "FAILED: $Version is not healthy. Rolling back to '$previous'."
    Set-ItemProperty $sitePath -Name physicalPath -Value $previous
    Invoke-AppPoolRestart $AppPoolName
    Write-Output 'Rolled back. Check the Application event log and the stdout log for the cause.'
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
    exit 1     # non-zero exit = the pipeline (and SSM) report the deploy as failed
}

# ---------------------------------------------------------------------------
Write-Step "5. Clean up"
Remove-Item $zip -Force -ErrorAction SilentlyContinue
# Keep the newest $KeepReleases folders, never deleting the live one or the one we just rolled forward from.
Get-ChildItem "$SiteRoot\releases" -Directory |
    Sort-Object LastWriteTime -Descending |
    Select-Object -Skip $KeepReleases |
    Where-Object { $_.FullName -ne $releaseDir -and $_.FullName -ne $previous } |
    ForEach-Object { Remove-Item $_.FullName -Recurse -Force; Write-Output "Removed old release $($_.Name)" }

Write-Output "`nDone. Live release: $Version"
