<#
.SYNOPSIS
    Checks that Install-WebServer.ps1 did its job. Prints PASS/FAIL per check.

.DESCRIPTION
    Read-only: changes nothing. Run it after the install script, after a rebuild,
    or after a break-and-fix drill to see exactly what is broken.
    Exit code 0 = all checks passed, 1 = at least one failed (usable from SSM or a pipeline).
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'SiteRoot',
    Justification = 'Used inside the Add-Check script blocks; the analyzer cannot see usage there.')]
[CmdletBinding()]
param(
    [string]$SiteName    = 'LabSite',
    [string]$AppPoolName = 'LabAppPool',
    [string]$SiteRoot    = 'C:\sites\lab'
)

Import-Module WebAdministration -ErrorAction Stop

$results = New-Object System.Collections.Generic.List[object]

# Runs one test. Any error inside the test counts as FAIL instead of stopping the whole script.
function Add-Check([string]$Step, [string]$Check, [scriptblock]$Test) {
    $ok = $false
    try { $ok = [bool](& $Test) } catch { $ok = $false }
    $outcome = 'FAIL'
    if ($ok) { $outcome = 'PASS' }
    $results.Add([pscustomobject]@{ Step = $Step; Check = $Check; Result = $outcome })
}

# 1. IIS
Add-Check '1' 'IIS features installed' {
    -not (Get-WindowsFeature Web-Server, Web-Http-Logging, Web-Request-Monitor | Where-Object { -not $_.Installed })
}
Add-Check '1' 'W3SVC service running' { (Get-Service W3SVC).Status -eq 'Running' }

# 2. Hosting Bundle
Add-Check '2' 'ASP.NET Core 10 runtime present' {
    Test-Path "$env:ProgramFiles\dotnet\shared\Microsoft.AspNetCore.App\10.*"
}

# 3. ASP.NET Core Module
Add-Check '3' 'AspNetCoreModuleV2 registered in IIS' {
    Get-WebGlobalModule -Name 'AspNetCoreModuleV2' -ErrorAction SilentlyContinue
}

# 4. Folders
Add-Check '4' 'releases, current, logs folders exist' {
    (Test-Path "$SiteRoot\releases") -and (Test-Path "$SiteRoot\current") -and (Test-Path "$SiteRoot\logs")
}

# 5. App pool
Add-Check '5' "App pool $AppPoolName exists" { Test-Path "IIS:\AppPools\$AppPoolName" }
Add-Check '5' 'App pool is No Managed Code' {
    (Get-ItemProperty "IIS:\AppPools\$AppPoolName").managedRuntimeVersion -eq ''
}
Add-Check '5' 'App pool is Started' { (Get-WebAppPoolState -Name $AppPoolName).Value -eq 'Started' }

# 6. Sites
Add-Check '6' 'Default Web Site stopped (or absent)' {
    (-not (Test-Path 'IIS:\Sites\Default Web Site')) -or ((Get-WebsiteState -Name 'Default Web Site').Value -eq 'Stopped')
}
Add-Check '6' "$SiteName is Started" { (Get-WebsiteState -Name $SiteName).Value -eq 'Started' }
Add-Check '6' "$SiteName has an http binding on port 80" {
    @((Get-WebBinding -Name $SiteName -Protocol http).bindingInformation) -contains '*:80:'
}

# 7. Permissions (icacls prints lines like "IIS APPPOOL\LabAppPool:(OI)(CI)(RX)")
Add-Check '7' 'App pool can read the site root' {
    (icacls $SiteRoot) -match [regex]::Escape("IIS APPPOOL\${AppPoolName}:(OI)(CI)(RX)")
}
Add-Check '7' 'App pool can modify logs' {
    (icacls "$SiteRoot\logs") -match [regex]::Escape("IIS APPPOOL\${AppPoolName}:(OI)(CI)(M)")
}

# 8. Windows Firewall
Add-Check '8' 'HTTP inbound firewall rule enabled' {
    Get-NetFirewallRule -DisplayName 'World Wide Web Services (HTTP*' -ErrorAction SilentlyContinue |
        Where-Object { $_.Enabled -eq 'True' -and $_.Direction -eq 'Inbound' }
}

# 9. End-to-end
Add-Check '9' 'http://localhost/ returns 200' {
    (Invoke-WebRequest -Uri 'http://localhost/' -UseBasicParsing).StatusCode -eq 200
}

# 10. HTTPS (only after New-LabCertificate.ps1 has run)
if (Get-WebBinding -Name $SiteName -Protocol https) {
    Add-Check '10' "$SiteName https binding has a certificate" {
        (Get-WebBinding -Name $SiteName -Protocol https).certificateHash
    }
    Add-Check '10' 'Bound certificate valid for 30+ days' {
        $hash = (Get-WebBinding -Name $SiteName -Protocol https).certificateHash
        (Get-Item "Cert:\LocalMachine\My\$hash").NotAfter -gt (Get-Date).AddDays(30)
    }
    Add-Check '10' 'https://localhost/ returns 200' {
        (Invoke-WebRequest -Uri 'https://localhost/' -UseBasicParsing).StatusCode -eq 200
    }
}

$results | Format-Table -AutoSize

$failed = @($results | Where-Object Result -eq 'FAIL').Count
if ($failed -gt 0) {
    Write-Output "$failed check(s) failed."
    exit 1
}
Write-Output 'All checks passed.'
