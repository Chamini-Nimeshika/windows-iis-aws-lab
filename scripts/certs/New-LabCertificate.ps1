<#
.SYNOPSIS
    Creates a self-signed TLS certificate for LabSite, binds it to HTTPS (443), and removes the previous lab certificate.

.DESCRIPTION
    Running it again = certificate rotation: a new certificate is created and bound, then the old one is deleted.
      1. Work out the DNS names (default: this server's EC2 public DNS name + localhost)
      2. Create the certificate in Cert:\LocalMachine\My (RSA 2048, SHA-256)
      3. Trust its PUBLIC part on this server (LocalMachine\Root): lab only, so health checks over HTTPS work
      4. Create the https binding on port 443 if missing, and attach the new certificate
      5. Recycle the app pool (so the app learns the HTTPS port and starts redirecting HTTP to HTTPS)
      6. Test https://localhost/
      7. Delete the previous lab certificate(s) unless -KeepOld
      8. Print the public certificate (PEM) so you can trust it on your laptop

    Lab only. In production: a CA-issued certificate (e.g. ACM on a load balancer, or an internal CA), never self-signed.

.EXAMPLE
    .\New-LabCertificate.ps1                  # 90-day certificate
    .\New-LabCertificate.ps1 -ValidDays 20    # short certificate to make the CertDaysLeft alarm fire
#>
[CmdletBinding()]
param(
    [string[]]$DnsName,                                        # default: EC2 public DNS name + localhost
    [int]$ValidDays       = 90,
    [string]$SiteName     = 'LabSite',
    [string]$AppPoolName  = 'LabAppPool',
    [string]$FriendlyName = 'LabSite TLS (self-signed lab)',   # how this script recognises its own certificates
    [switch]$KeepOld
)

$ErrorActionPreference = 'Stop'
Import-Module WebAdministration

function Write-Step([string]$Message) { Write-Output "`n==> $Message" }

# Reads this instance's public DNS name from the EC2 instance metadata service (IMDSv2: token first).
function Get-PublicDnsName {
    $token = Invoke-RestMethod -Method Put -Uri 'http://169.254.169.254/latest/api/token' `
        -Headers @{ 'X-aws-ec2-metadata-token-ttl-seconds' = '300' }
    Invoke-RestMethod -Uri 'http://169.254.169.254/latest/meta-data/public-hostname' `
        -Headers @{ 'X-aws-ec2-metadata-token' = $token }
}

# ---------------------------------------------------------------------------
Write-Step '1. DNS names'
if (-not $DnsName) { $DnsName = @((Get-PublicDnsName), 'localhost') }
# Browsers check the SAN (Subject Alternative Name) list, not the old CN field.
# localhost is included so scripts on the server (deploy health check, metrics) can call https://localhost.
Write-Output "SAN entries: $($DnsName -join ', ')"

$previous = @(Get-ChildItem Cert:\LocalMachine\My | Where-Object FriendlyName -eq $FriendlyName)

# ---------------------------------------------------------------------------
Write-Step "2. Create certificate (valid $ValidDays days)"
$cert = New-SelfSignedCertificate -DnsName $DnsName `
    -CertStoreLocation 'Cert:\LocalMachine\My' `
    -NotAfter (Get-Date).AddDays($ValidDays) `
    -FriendlyName $FriendlyName `
    -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 `
    -KeyExportPolicy Exportable          # allows a password-protected .pfx export later
Write-Output "Thumbprint: $($cert.Thumbprint)  Expires: $($cert.NotAfter)"

# ---------------------------------------------------------------------------
Write-Step '3. Trust the public certificate on this server (lab only)'
# Only the public part goes into Root; the private key stays in My.
$publicOnly = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($cert.RawData)
$root = New-Object System.Security.Cryptography.X509Certificates.X509Store('Root', 'LocalMachine')
$root.Open('ReadWrite')
$root.Add($publicOnly)
$root.Close()

# ---------------------------------------------------------------------------
Write-Step "4. HTTPS binding on $SiteName :443"
if (-not (Get-WebBinding -Name $SiteName -Protocol https)) {
    New-WebBinding -Name $SiteName -Protocol https -Port 443 -IPAddress '*'
    Write-Output 'Created https binding.'
}
$binding = Get-WebBinding -Name $SiteName -Protocol https
if ($binding.certificateHash) { $binding.RemoveSslCertificate() }   # detach the old certificate first
$binding.AddSslCertificate($cert.Thumbprint, 'My')
Write-Output "Bound certificate $($cert.Thumbprint) to https://*:443"

# ---------------------------------------------------------------------------
Write-Step '5. Recycle the app pool'
# The ASP.NET Core Module tells the app its HTTPS port when the worker process starts.
if ((Get-WebAppPoolState -Name $AppPoolName).Value -eq 'Started') { Restart-WebAppPool -Name $AppPoolName }

# ---------------------------------------------------------------------------
Write-Step '6. Test https://localhost/'
Start-Sleep -Seconds 2
$response = Invoke-WebRequest -Uri 'https://localhost/' -UseBasicParsing
Write-Output "HTTPS response: $($response.StatusCode)"

# ---------------------------------------------------------------------------
Write-Step '7. Remove previous lab certificate(s)'
if ($KeepOld) {
    Write-Output 'Skipped (-KeepOld).'
} else {
    foreach ($old in $previous) {
        Remove-Item "Cert:\LocalMachine\My\$($old.Thumbprint)" -DeleteKey    # -DeleteKey also deletes the private key file
        Remove-Item "Cert:\LocalMachine\Root\$($old.Thumbprint)" -ErrorAction SilentlyContinue
        Write-Output "Removed $($old.Thumbprint) (expired $($old.NotAfter))"
    }
    if (-not $previous) { Write-Output 'Nothing to remove.' }
}

# ---------------------------------------------------------------------------
Write-Step '8. Public certificate (safe to copy: it contains no private key)'
$pem = "-----BEGIN CERTIFICATE-----`r`n" +
       [Convert]::ToBase64String($cert.RawData, 'InsertLineBreaks') +
       "`r`n-----END CERTIFICATE-----"
Write-Output $pem
Write-Output "`nBrowse: https://$($DnsName[0])/"
