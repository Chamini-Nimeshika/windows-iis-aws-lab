# Windows IIS on AWS: Automated Hosting Lab

[![ci-cd](https://github.com/Chamini-Nimeshika/windows-iis-aws-lab/actions/workflows/ci-cd.yml/badge.svg)](https://github.com/Chamini-Nimeshika/windows-iis-aws-lab/actions/workflows/ci-cd.yml)

An ASP.NET Core application hosted on **Windows Server + IIS on AWS EC2**, configured entirely with **idempotent PowerShell**, served over **HTTPS** on a custom domain, and deployed by a **GitHub Actions** pipeline through **AWS Systems Manager**: no stored AWS keys, no open admin ports, and automatic rollback on a failed health check.

> **Live site:** https://chamini-iislab.work.gd/ (self-signed lab certificate; your browser will warn. See [HTTPS and certificates](#https-and-certificate-management).)
> `/health` returns the app's health · `/version` returns the Git commit currently deployed

---

## Table of contents

- [Why this project](#why-this-project)
- [Architecture](#architecture)
- [What this project demonstrates](#what-this-project-demonstrates)
- [Tech stack](#tech-stack)
- [Repository structure](#repository-structure)
- [How it works](#how-it-works)
- [Best practices applied](#best-practices-applied)
- [Security design](#security-design)
- [Getting started](#getting-started)
- [Operations and troubleshooting](#operations-and-troubleshooting)
- [Incidents and lessons learned](#incidents-and-lessons-learned)
- [Cost and teardown](#cost-and-teardown)
- [What I would change for production](#what-i-would-change-for-production)
- [Roadmap](#roadmap)
- [Screenshots](#screenshots)

---

## Why this project

Many enterprise workloads still run on **Windows Server and IIS**. I built this lab to understand that platform properly, not just follow steps: how IIS hosts a modern .NET app, how certificates and HTTPS really work, and how to deploy to Windows servers **safely and repeatably** without anyone logging in to click through a GUI.

The app itself is Microsoft's standard ASP.NET Core template on purpose: the focus is **hosting, automation, security and operations**, not application code.

---

## Architecture

```mermaid
flowchart LR
    dev["Developer<br/>git push to main"] --> gha["GitHub Actions<br/>lint → build → deploy"]
    gha -- "OIDC token → short-lived credentials" --> sts["AWS STS"]
    gha -- "upload release zip" --> s3[("S3 artifact bucket<br/>releases/commit-sha/")]
    gha -- "send-command" --> ssm["AWS Systems Manager<br/>Run Command"]
    ssm -- "SSM agent (outbound 443 only)" --> ec2["Windows Server EC2<br/>IIS + ASP.NET Core"]
    ec2 -- "download release (instance IAM role)" --> s3
    user["Users"] -- "HTTPS<br/>chamini-iislab.work.gd" --> ec2
    admin["Admin"] -- "Session Manager / Fleet Manager<br/>(no RDP port open)" --> ssm
```

**Key properties**

- **No inbound admin ports.** RDP (3389) and WinRM are never opened; administration goes through SSM Session Manager and Fleet Manager.
- **No long-lived AWS credentials anywhere.** The server uses an **IAM instance role**; GitHub Actions uses **OIDC federation**.
- **Build once, deploy the same artifact.** Each commit produces one immutable zip, stored in S3 under its commit SHA.
- **Stable address.** An Elastic IP plus a DNS **A record** for `chamini-iislab.work.gd`.

---

## What this project demonstrates

| Area | What I implemented |
| --- | --- |
| **Windows Server administration** | IIS role and features, app pools, sites, bindings, NTFS permissions for app pool identities, Windows Firewall, event logs, certificate store |
| **PowerShell automation** | Idempotent bootstrap script, verification script with exit codes, deployment script with rollback, certificate scripts |
| **Application hosting** | ASP.NET Core in-process hosting via the ASP.NET Core Module (ANCM) and the .NET Hosting Bundle |
| **Certificates & TLS** | Self-signed certificate lifecycle: creation, SAN names, binding, trust chain, rotation, expiry detection |
| **AWS** | EC2, IAM roles and least-privilege policies, S3 (private, versioned, encrypted), Systems Manager (Session Manager, Fleet Manager, Run Command), Elastic IP, CloudTrail for debugging |
| **CI/CD** | GitHub Actions with lint, build and deploy stages, OIDC to AWS, environment protection, concurrency control |
| **Operations** | Health and version endpoints, release folders with automatic rollback, break-and-fix drills, runbook |

---

## Tech stack

| Layer | Technology |
| --- | --- |
| Cloud | AWS (EC2, IAM, S3, Systems Manager, STS, CloudTrail), region `ap-south-1` |
| OS / web server | Windows Server, IIS 10 |
| Application | ASP.NET Core (.NET 10), Razor Pages template + `/health` and `/version` |
| Runtime on server | ASP.NET Core Hosting Bundle (runtime + ASP.NET Core Module V2) |
| Automation | Windows PowerShell 5.1, AWS Tools for PowerShell |
| CI/CD | GitHub Actions, PSScriptAnalyzer, AWS CLI, OIDC |
| DNS / TLS | DNSExit (A record → Elastic IP), self-signed RSA-2048 / SHA-256 certificate |

---

## Repository structure

```text
windows-iis-aws-lab/
├── app/                                  # ASP.NET Core app (dotnet new webapp) + /health and /version
├── scripts/
│   ├── bootstrap/Install-WebServer.ps1   # turns a fresh Windows Server into a configured IIS host (idempotent)
│   ├── test/Test-WebServer.ps1           # read-only PASS/FAIL checks for every bootstrap step (+ HTTPS)
│   ├── deploy/Deploy-App.ps1             # versioned deploy with health check and automatic rollback
│   └── certs/
│       ├── New-LabCertificate.ps1        # create/bind/rotate the HTTPS certificate
│       └── Get-ExpiringCertificates.ps1  # report certificates expiring within N days (exit code 1 if any)
├── .github/workflows/ci-cd.yml           # lint → build → deploy pipeline
└── docs/                                 # runbook, decisions, notes
```

---

## How it works

### 1. Server bootstrap: `Install-WebServer.ps1`

Turns a fresh Windows Server into a web host in nine steps. **Every step checks the current state before changing anything**, so the script can be run any number of times safely.

1. Install IIS, HTTP logging and request monitoring
2. Install the .NET Hosting Bundle silently, then restart IIS so it loads the ASP.NET Core Module
3. Verify `AspNetCoreModuleV2` is registered
4. Create `C:\sites\lab\{releases,current,logs}` and a placeholder page
5. Create the `LabAppPool` app pool with **No Managed Code** (ASP.NET Core brings its own runtime)
6. Stop the Default Web Site (and its auto-start), create `LabSite` on port 80
7. Grant the app pool identity read access to the site and modify access to `logs\` only
8. Ensure the Windows Firewall HTTP rule is enabled
9. Test `http://localhost/` returns 200

`Test-WebServer.ps1` then verifies every step independently and exits `0` (all pass) or `1` (something failed), which makes it usable after a rebuild, during a drill, or from automation.

### 2. Deployment: `Deploy-App.ps1`

Uses **side-by-side release folders** instead of overwriting files in place:

```text
LabSite ──► C:\sites\lab\releases\<previous-sha>    (serving users)
1. download releases/<sha>/app-<sha>.zip from S3 (instance role, no keys)
2. extract to C:\sites\lab\releases\<sha>            (old version keeps serving meanwhile)
3. repoint the IIS site's physical path, recycle the app pool
4. health check: /health = 200 AND /version = <sha>   (retries during cold start)
5a. healthy   → done; keep the 5 newest release folders
5b. unhealthy → repoint to the previous folder, recycle, exit 1
```

**Why this design:** with in-process hosting, the running app's DLLs are locked, so overwriting in place forces downtime and risks a half-updated site. A new folder per version means **no locked files, an all-or-nothing switch, and rollback in seconds**. Checking `/version` as well as `/health` guarantees the *new* build is the one answering, not the old one.

**Proven by a deliberate failure test:** I pushed a build that throws before `app.Run()`. The new release crashed on startup (HTTP 500.30); the script retried the health check for 60 seconds, switched IIS back to the previous release, and exited with code 1, so the pipeline turned red while users stayed on the working version. The Application event log showed the new release failing to load and the previous release starting successfully moments later. `git revert HEAD` then restored a green pipeline.

### 3. CI/CD pipeline: `.github/workflows/ci-cd.yml`

| Job | What it does | Why |
| --- | --- | --- |
| **lint** | PSScriptAnalyzer on all scripts; fails on warnings and errors | Catches script defects before they reach a server |
| **build** | `dotnet publish`, stamps the commit SHA into `version.txt`, zips the output | One immutable artifact per commit |
| **deploy** | OIDC → temporary AWS credentials → upload zip + `Deploy-App.ps1` to `s3://…/releases/<sha>/` → SSM Run Command runs `Deploy-App.ps1` on the server → polls the result → prints the server's output → passes or fails on the exit code | Deploys without opening any port to GitHub; a rollback on the server turns the pipeline red |

Supporting details: `environment: production` (deploy is limited to `main`), `concurrency` (no overlapping deploys), `paths-ignore` (documentation changes don't trigger deploys), `-NonInteractive` (unattended scripts fail fast instead of waiting for input), and the deploy script is **shipped with each release** so deploy logic is versioned with the code it deploys.

### 4. HTTPS and certificate management

- `New-LabCertificate.ps1` creates an RSA-2048 / SHA-256 certificate whose **SAN** list contains `chamini-iislab.work.gd` and `localhost`, binds it to `https://*:443`, recycles the app pool, tests HTTPS, and **removes the previous lab certificate**. Running it again *is* certificate rotation.
- `localhost` is included and the public certificate is trusted on the server itself, so the deploy health check keeps working after the app starts redirecting HTTP to HTTPS.
- `Get-ExpiringCertificates.ps1 -Days 30` lists certificates expiring soon and exits `1` if any are found, so it can be run across many servers with SSM Run Command.
- The certificate is self-signed **by design for the lab**; see [What I would change for production](#what-i-would-change-for-production).

---

## Best practices applied

| Practice | How it is applied here | Why it matters |
| --- | --- | --- |
| **Infrastructure configured as code** | Server built by `Install-WebServer.ps1`, not by clicking in IIS Manager | Any server can be rebuilt identically; Git is the source of truth |
| **Idempotency** | Every bootstrap step checks state first; deploying the live version only re-checks health | Safe re-runs; the same script works on fresh and half-configured servers |
| **Verify, don't assume** | `Test-WebServer.ps1` with PASS/FAIL per step and a meaningful exit code | Rebuilds and fixes are proven, and drills point straight at the cause |
| **Immutable, traceable artifacts** | Built once per commit, stored as `releases/<sha>/app-<sha>.zip`; `/version` shows the SHA | What was tested is exactly what runs; "what's deployed?" is answered in seconds |
| **Safe deployments** | Side-by-side release folders, health check, automatic rollback, `exit 1` on failure | Failed releases never stay live; rollback takes seconds |
| **No long-lived credentials** | IAM instance role on the server; OIDC federation for GitHub Actions; no secrets stored in GitHub | Nothing to leak or rotate |
| **Least privilege** | Server can only `s3:GetObject` on `releases/*`; pipeline can only upload releases and run one SSM document on one instance; app pool identity gets read-only access except to `logs\` | A compromised component can do very little |
| **Tight OIDC trust** | Trust policy pins `aud`, and a `sub` containing the owner and repository **immutable IDs** plus the `production` environment, which GitHub limits to `main` | Only this repository's production deploys can assume the role; protects against repo-name takeover |
| **No open admin ports** | Session Manager and Fleet Manager over the SSM agent's outbound connection | Removes the most-attacked entry points (RDP/WinRM) |
| **Defence in depth on the network** | Security group restricts HTTP/HTTPS to an allow-listed IP; Windows Firewall also enforced | Traffic must pass two independent controls |
| **Secure storage** | S3 bucket private (Block Public Access), versioned, SSE-S3 encrypted, ACLs disabled | No public exposure; recoverable objects |
| **Test the failure path** | Rollback verified with a deliberately broken release, which also exposed (and led to fixing) a health check bug | A safety mechanism that has never been seen failing is not proven |
| **Fail fast** | `$ErrorActionPreference = 'Stop'`, mandatory parameters without placeholder defaults, `-NonInteractive` in automation | Errors surface immediately with a clear message instead of silent misbehaviour |
| **Lint in CI, suppress narrowly** | PSScriptAnalyzer gates the pipeline; one documented false positive suppressed for one parameter only | Quality gate stays meaningful |
| **Separation of build and run** | The server never builds; it only runs published output with the Hosting Bundle | Smaller attack surface; consistent builds |
| **Keep apps out of the web root defaults** | One folder per site under `C:\sites`, admin scripts in `C:\scripts`, never in served folders | Isolation between sites; scripts never exposed by IIS |
| **Lifecycle awareness** | Built on the current Windows Server LTSC release | New builds start on a supported OS |
| **Cost guardrails** | AWS Budget alert, resource tagging (`Project=win-iis-lab`), instances stopped when idle | No surprise bills |
| **Documented operations** | Runbook entries for every failure met during the build | Faster, calmer incident response |

---

## Security design

- **Identity:** instance role (`AmazonSSMManagedInstanceCore` + read-only access to releases); GitHub deploy role reachable only through OIDC with pinned `aud`/`sub`.
- **Network:** no inbound admin ports; web ports allowed only from an allow-listed IP; outbound used by the SSM agent.
- **Instance metadata:** IMDSv2 tokens used by all scripts that query metadata.
- **Secrets:** none stored in the repository or in GitHub. Private keys and `.pfx` files are excluded by `.gitignore`.
- **TLS:** HTTPS with HTTP → HTTPS redirect; lab certificate is self-signed and documented as such.
- **Auditability:** every deploy is an SSM command (`deploy <short-sha>`) with output retained; failed role assumptions are visible in CloudTrail.

---

## Getting started

### Prerequisites

- AWS account (IAM user with MFA), region `ap-south-1`
- GitHub account and this repository
- On your laptop: Git, VS Code (PowerShell extension), .NET 10 SDK

### 1. AWS resources

1. IAM role for EC2 with `AmazonSSMManagedInstanceCore` and an inline policy allowing `s3:GetObject` on `arn:aws:s3:::<bucket>/releases/*`.
2. S3 bucket: Block Public Access on, versioning on, default encryption SSE-S3.
3. EC2: Windows Server Base AMI, `t3.medium`, encrypted gp3 root volume, the IAM role above, security group **without** RDP/WinRM rules.
4. Elastic IP associated with the instance; DNS A record pointing your domain to it.

### 2. Configure the server (Session Manager, PowerShell as Administrator)

```powershell
New-Item C:\scripts -ItemType Directory -Force | Out-Null; Set-Location C:\scripts
$base = 'https://raw.githubusercontent.com/Chamini-Nimeshika/windows-iis-aws-lab/main/scripts'
'bootstrap/Install-WebServer.ps1','test/Test-WebServer.ps1','certs/New-LabCertificate.ps1','certs/Get-ExpiringCertificates.ps1' |
    ForEach-Object { Invoke-WebRequest "$base/$_" -OutFile (Split-Path $_ -Leaf) -UseBasicParsing }

powershell -ExecutionPolicy Bypass -File .\Install-WebServer.ps1
powershell -ExecutionPolicy Bypass -File .\New-LabCertificate.ps1
powershell -ExecutionPolicy Bypass -File .\Test-WebServer.ps1     # all checks should PASS
```

### 3. Configure CI/CD

1. IAM → Identity providers → add OpenID Connect provider `https://token.actions.githubusercontent.com`, audience `sts.amazonaws.com`.
2. IAM role `gha-win-iis-lab-deploy` with a trust policy for that provider (`aud` = `sts.amazonaws.com`, `sub` = `repo:<owner>@<owner-id>/<repo>@<repo-id>:environment:production`) and permissions: `s3:PutObject` on `releases/*`, `ssm:SendCommand` on the instance and `AWS-RunPowerShellScript`, `ssm:GetCommandInvocation`.
3. GitHub → Settings → Environments → `production`, restricted to `main`.
4. GitHub → Settings → Secrets and variables → Actions → **Variables**: `AWS_DEPLOY_ROLE_ARN`, `ARTIFACT_BUCKET`, `INSTANCE_ID`.
5. Push to `main`: the pipeline lints, builds and deploys.

---

## Operations and troubleshooting

### Quick health checks

```powershell
.\Test-WebServer.ps1                         # full PASS/FAIL report
Invoke-WebRequest https://localhost/version -UseBasicParsing | Select-Object -Expand Content
.\Get-ExpiringCertificates.ps1 -Days 30
```

### Where to look

| Question | Location |
| --- | --- |
| Is the app pool stopped or crashing? | Event Viewer → System, source **WAS** (e.g. event 5002 = rapid-fail protection) |
| Why did the app fail to start (500.30)? | Event Viewer → Application, source **IIS AspNetCore Module V2**; optional stdout log in `C:\sites\lab\logs` |
| Which requests did IIS serve? | `C:\inetpub\logs\LogFiles\W3SVC<id>\` |
| Why did users get a 503 with no IIS log entry? | `C:\Windows\System32\LogFiles\HTTPERR\` (reason `AppOffline` = app pool stopped) |
| Which version is live? | `/version`, or the site's physical path in IIS |
| Why did the pipeline fail? | Deploy job log → "server output" section; SSM → Run Command history |
| Why was OIDC denied? | CloudTrail Event history → `AssumeRoleWithWebIdentity` → `userIdentity.userName` (the real `sub`) |

### Common symptoms

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| HTTP 503 Service Unavailable | App pool stopped | `Start-WebAppPool LabAppPool`; if it stops again, find the crash cause first |
| HTTP 500.30 after deploy | App fails at startup | Deploy script rolls back automatically; read the Application log, fix, redeploy |
| HTTP 500.19 | Hosting Bundle missing or app pool can't read the folder | Reinstall the bundle and restart IIS / restore folder permissions |
| Pipeline green but site broken | Health check or exit code not reflecting reality | Run `Deploy-App.ps1` as a whole file and check `$LASTEXITCODE`; inspect what the health function actually returns |
| Browser times out (no error page) | Network layer: security group, Windows Firewall, or changed IP | Check the rules and the DNS record; an HTTP error code means the app layer instead |
| Certificate warning | Self-signed, expired, or name not in the SAN list | Browse by the domain name; run `New-LabCertificate.ps1` to rotate |

---

## Incidents and lessons learned

Real problems met while building this, and what each taught me:

| What happened | Root cause | Lesson |
| --- | --- | --- |
| `Get-WindowsFeature` "is not recognized" | Session not running the expected 64-bit Windows PowerShell on the server | Read the exception type, then check the machine, the bitness and the module list before changing code |
| Low disk space warning on C: | Windows Server's OS, component store and update cache filled most of a minimal root volume | Measure before deleting; clean with supported tools (DISM) and size Windows root volumes with headroom |
| Pipeline blocked by PSScriptAnalyzer | False positive: a parameter used only inside script blocks | Treat lint findings as real until proven otherwise; suppress narrowly with a written justification |
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | GitHub's OIDC `sub` included immutable owner and repository IDs (`owner@id/repo@id`); the trust policy expected names only | Debug access errors from the request AWS actually received (CloudTrail), not from re-reading your own config |
| **Pipeline green while the site returned 500.30** (found during the rollback test) | In PowerShell a function returns everything written to the output stream: the health check's `Write-Output` retry messages turned `$false` into a non-empty array, which evaluates as true | Functions that return a value must not write other output; use `Write-Information`/`Write-Verbose` for messages. Test failure paths, not only the happy path |
| Build failed with `CS8300: Merge conflict marker encountered` | Reverting an older commit conflicted with later changes to the same lines; the conflict markers were committed | After a revert or merge: `git status`, resolve, search for markers, build locally, then commit. The build stage stopped it before deploy |
| First "crash" test didn't fail | The `throw` was placed after `app.Run()`, which blocks until shutdown, so it never ran during startup | Understand the app's startup lifecycle before designing a failure test |
| HTTP 503 drill | App pool stopped; served by HTTP.sys because no worker process existed | Know which layer answered: HTTPERR vs IIS logs vs event logs |

---

## Cost and teardown

Designed to cost a few dollars at most:

- `t3.medium` Windows instance is **stopped whenever idle**; a stopped instance costs only EBS storage.
- S3 usage is a few megabytes; transfer from S3 to EC2 in the same region is free.
- The Elastic IP is charged hourly while allocated (attached or not), so it is **released at teardown**.
- An AWS Budget alert and the `Project=win-iis-lab` tag keep spending visible.

**Teardown:** terminate the instance → disassociate and **release the Elastic IP** → empty and delete the S3 bucket → delete the IAM roles and the OIDC provider if no longer needed → remove the DNS record.

---

## What I would change for production

| Lab choice | Production approach |
| --- | --- |
| One server with a public IP | Private subnets across two Availability Zones, an **Auto Scaling group** behind an **Application Load Balancer**; no public IPs on instances |
| Elastic IP + A record | **Route 53 alias record** to the load balancer |
| Self-signed certificate on the server | **ACM certificate** on the load balancer (DNS-validated, auto-renewing), or an internal CA (AWS Private CA / AD CS) for internal apps |
| Server configured by a bootstrap script | **Golden AMIs** built with EC2 Image Builder, hardened to **CIS benchmarks** |
| Single-server deploy with brief recycle | **Rolling or blue/green** deployments behind the load balancer |
| Outbound through a public IP | **NAT gateway** or **VPC endpoints** for SSM, S3 and CloudWatch |
| Resources created in the console | **Terraform** modules with remote state and locking |
| Manual patching | **SSM Patch Manager** with baselines and maintenance windows |
| Local event logs | Centralised logs and metrics in **CloudWatch**, alarms with automated remediation |
| Standalone server | Domain-joined (AWS Managed Microsoft AD) with Group Policy |

---

## Roadmap

- [ ] **Monitoring with CloudWatch:** agent for memory/disk metrics and Windows/IIS/HTTPERR logs; custom `SiteHealthy` and `CertDaysLeft` metrics; SNS email alarms; CPU anomaly detection
- [ ] **Automated remediation:** alarm → SSM Run Command to recover a stopped app pool
- [ ] **Terraform** for all AWS resources (IAM, S3, security groups, EC2, OIDC provider and deploy role)
- [ ] **Trusted certificate:** Let's Encrypt via win-acme, or ALB + ACM
- [ ] **GitLab CI** version of the pipeline for comparison
- [ ] Update GitHub Actions to their Node 24-based major versions
- [x] Rollback verified with a deliberately broken release
- [ ] Written postmortem for the health check bug

---

## Screenshots

> _Add images to `docs/images/` and update the paths below._

| | |
| --- | --- |
| Green pipeline run | `docs/images/pipeline-green.png` |
| Red run with automatic rollback (server output) | `docs/images/pipeline-rollback.png` |
| Deploy job server output | `docs/images/deploy-output.png` |
| Site over HTTPS with `/version` | `docs/images/site-https.png` |
| IIS site and app pool | `docs/images/iis-manager.png` |
| `Test-WebServer.ps1` all PASS | `docs/images/test-webserver.png` |

---

**Author:** Chamini Nimeshika · DevOps / Cloud Engineer
Built as a hands-on lab for Windows Server engineering on AWS.
