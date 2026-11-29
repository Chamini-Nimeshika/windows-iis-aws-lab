<#
.SYNOPSIS
    Lists certificates that expire within N days (including already-expired ones).

.DESCRIPTION
    Read-only. Exit code 0 = nothing expiring, 1 = at least one certificate expires within -Days.
    The exit code lets SSM Run Command, a scheduled task or a pipeline act on the result,
    e.g. run it across 50 servers with SSM and collect the failures.

.EXAMPLE
    .\Get-ExpiringCertificates.ps1               # within 30 days
    .\Get-ExpiringCertificates.ps1 -Days 120     # wider window (your 90-day lab cert will show up)
#>
[CmdletBinding()]
param(
    [int]$Days         = 30,
    [string]$StorePath = 'Cert:\LocalMachine\My'      # the machine's Personal store, where server certs live
)

$now   = Get-Date
$limit = $now.AddDays($Days)

$expiring = @(
    Get-ChildItem -Path $StorePath |
        Where-Object { $_.NotAfter -lt $limit } |
        Sort-Object NotAfter |
        Select-Object Subject, FriendlyName, Thumbprint, NotAfter,
            @{ Name = 'DaysLeft'; Expression = { [int][math]::Floor(($_.NotAfter - $now).TotalDays) } }
)

if ($expiring.Count -gt 0) {
    $expiring | Format-Table -AutoSize | Out-String -Width 200 | Write-Output
    Write-Output "$($expiring.Count) certificate(s) in $StorePath expire within $Days days."
    exit 1
}

Write-Output "No certificates in $StorePath expire within $Days days."
exit 0
