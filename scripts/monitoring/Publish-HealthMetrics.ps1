<#
.SYNOPSIS
    Publishes two custom CloudWatch metrics for the lab site: SiteHealthy (1/0) and CertDaysLeft.

.DESCRIPTION
    Runs every 5 minutes as a scheduled task (SYSTEM). Uses the instance's IAM role, so no keys.
      SiteHealthy  = 1 if http://localhost/health returns 200 (following the redirect to HTTPS), else 0
      CertDaysLeft = days until the certificate BOUND to LabSite's https binding expires (0 if none bound)
    Why custom metrics: the CloudWatch agent collects OS counters, but it can't call your app or read
    which certificate IIS is actually serving. App-specific health is what custom metrics are for.

    Namespace: WinIisLab   Dimension: InstanceId
#>
[CmdletBinding()]
param(
    [string]$SiteName  = 'LabSite',
    [string]$Namespace = 'WinIisLab',
    [string]$Region    = 'ap-south-1',
    [string]$HealthUrl = 'http://localhost/health'
)

$ErrorActionPreference = 'Stop'
Import-Module WebAdministration

# The CloudWatch types (MetricDatum, Dimension) exist only after the AWS module is loaded.
if (Get-Module -ListAvailable -Name AWSPowerShell) { Import-Module AWSPowerShell }
elseif (Get-Module -ListAvailable -Name AWS.Tools.CloudWatch) { Import-Module AWS.Tools.CloudWatch }
else { throw 'AWS Tools for PowerShell not found.' }

# Instance ID from the instance metadata service (IMDSv2: get a token first).
$token = Invoke-RestMethod -Method Put -Uri 'http://169.254.169.254/latest/api/token' `
    -Headers @{ 'X-aws-ec2-metadata-token-ttl-seconds' = '300' }
$instanceId = Invoke-RestMethod -Uri 'http://169.254.169.254/latest/meta-data/instance-id' `
    -Headers @{ 'X-aws-ec2-metadata-token' = $token }

# --- SiteHealthy -------------------------------------------------------------
$healthy = 0
try {
    $response = Invoke-WebRequest -Uri $HealthUrl -UseBasicParsing -TimeoutSec 10
    if ($response.StatusCode -eq 200) { $healthy = 1 }
} catch {
    $healthy = 0      # 503 (pool stopped), 500.30 (app crashed), timeout... all count as unhealthy
}

# --- CertDaysLeft ------------------------------------------------------------
$daysLeft = 0
$binding = Get-WebBinding -Name $SiteName -Protocol https
if ($binding -and $binding.certificateHash) {
    $cert = Get-Item "Cert:\LocalMachine\My\$($binding.certificateHash)" -ErrorAction SilentlyContinue
    if ($cert) { $daysLeft = [math]::Floor(($cert.NotAfter - (Get-Date)).TotalDays) }
}

# --- Publish -----------------------------------------------------------------
function ConvertTo-MetricDatum([string]$Name, [double]$Value, [string]$Unit) {
    $dimension = New-Object Amazon.CloudWatch.Model.Dimension
    $dimension.Name  = 'InstanceId'
    $dimension.Value = $instanceId

    $datum = New-Object Amazon.CloudWatch.Model.MetricDatum
    $datum.MetricName = $Name
    $datum.Value      = $Value
    $datum.Unit       = $Unit
    # Create the list explicitly: newer AWS SDK versions leave collections empty (null) by default.
    $datum.Dimensions = New-Object 'System.Collections.Generic.List[Amazon.CloudWatch.Model.Dimension]'
    $datum.Dimensions.Add($dimension)
    return $datum
}

$data = @(
    (ConvertTo-MetricDatum -Name 'SiteHealthy'  -Value $healthy  -Unit 'Count'),
    (ConvertTo-MetricDatum -Name 'CertDaysLeft' -Value $daysLeft -Unit 'Count')
)
Write-CWMetricData -Namespace $Namespace -MetricData $data -Region $Region

Write-Output "$(Get-Date -Format s) published SiteHealthy=$healthy CertDaysLeft=$daysLeft for $instanceId"
