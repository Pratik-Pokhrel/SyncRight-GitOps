# Owner: Pratik Pokhrel
# Date Created: 2026/12/29
# Last Date Modified: 2026/12/30
# Description: runs an AWS work session for Sync-Right (start, stop, leftover check, hours log)

<#
.SYNOPSIS
  Runs an AWS work session for Sync-Right on EKS.

.DESCRIPTION
  start  Checks the AWS account and that the caller's public IP is in api_allowed_cidrs (stops if
         not), warns if site_allowed_cidrs is set and does not list it, applies 1-cluster and
         2-platform (Terraform shows each plan and asks before applying), writes the syncright-eks
         kubeconfig context, checks the cluster, deploys the app (through the laptop ArgoCD with
         -ArgoCD, otherwise with kubectl), waits for the load balancer and DNS record, then for the
         admin seed Job.
  stop   Lets ArgoCD go of the app (-ArgoCD), deletes the Gateway, the GatewayClass and the namespace
         in that order, waits until the EBS volume and the DNS records are gone, removes the cluster
         from ArgoCD (-ArgoCD), destroys 2-platform then 1-cluster (Terraform asks before each),
         removes the kubeconfig context and runs the leftover check.
  check  Runs the leftover check only.
  hours  Totals the logged session hours and a rough cost.

  Run it from Windows PowerShell; it finds the repo root by itself. Sessions are logged to
  logs/aws-sessions.log, which is gitignored. The script never answers Terraform's prompts: read
  each plan's "Plan:" line before typing yes.

.EXAMPLE
  .\scripts\aws-guard.ps1 start -ArgoCD
.EXAMPLE
  .\scripts\aws-guard.ps1 stop -ArgoCD
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true, Position = 0)]
  [ValidateSet('start', 'stop', 'check', 'hours')]
  [string]$Action,

  # Deploy and remove the app through the laptop ArgoCD (the VMs must be running).
  [switch]$ArgoCD,

  # The laptop ArgoCD server (NodePort on k8s-control).
  [string]$ArgoServer = '192.168.56.10:30444'
)

$ErrorActionPreference = 'Stop'

$AwsProfile  = 'syncright'     # aws login profile, for the AWS CLI
$TfProfile   = 'syncright-tf'  # bridge profile Terraform uses
$Region      = 'ap-southeast-2'
$ClusterName = 'syncright'
$Context     = 'syncright-eks'
$Zone        = 'syncright.pokhrel.me'
$AppName     = 'syncright-aws'
$Namespace   = 'syncright'
$HourlyCost  = 0.25            # rough USD per session hour, load balancer included

$RepoRoot = Split-Path -Parent $PSScriptRoot
$Cluster1 = Join-Path $RepoRoot 'terraform\aws\session\1-cluster'
$Platform = Join-Path $RepoRoot 'terraform\aws\session\2-platform'
$LogFile  = Join-Path $RepoRoot 'logs\aws-sessions.log'

function Write-Step([string]$Text) { Write-Host "`n== $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text)   { Write-Host " [OK] $Text" -ForegroundColor Green }
function Write-Warn([string]$Text) { Write-Host " [WARN] $Text" -ForegroundColor Yellow }

# Runs a native command and stops the script when it exits non-zero.
function Invoke-Checked([string]$What, [scriptblock]$Command) {
  & $Command
  if ($LASTEXITCODE -ne 0) { throw "$What failed (exit code $LASTEXITCODE)." }
}

function Confirm-Continue([string]$Question) {
  $answer = Read-Host "$Question [y/N]"
  return ($answer -eq 'y' -or $answer -eq 'Y')
}

# Polls $Test every $Seconds until it returns $true or $TimeoutMinutes pass.
function Wait-Until([string]$What, [int]$TimeoutMinutes, [int]$Seconds, [scriptblock]$Test) {
  $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
  while ((Get-Date) -lt $deadline) {
    if (& $Test) { return $true }
    Write-Host "    waiting for $What ..."
    Start-Sleep -Seconds $Seconds
  }
  return $false
}

function Write-Log([string]$Kind, [datetime]$Time) {
  $dir = Split-Path -Parent $LogFile
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
  Add-Content -Path $LogFile -Value ("{0} {1}" -f $Kind, $Time.ToUniversalTime().ToString('o'))
}

function Get-OpenSessionStart {
  if (-not (Test-Path $LogFile)) { return $null }
  $last = Get-Content $LogFile | Where-Object { $_ -match '^(start|stop) ' } | Select-Object -Last 1
  if ($last -and $last -match '^start (.+)$') { return [datetime]::Parse($Matches[1]).ToUniversalTime() }
  return $null
}

function Test-ClusterExists {
  $names = aws eks list-clusters --profile $AwsProfile --region $Region --query clusters --output text
  if ($LASTEXITCODE -ne 0) { throw 'aws eks list-clusters failed. Run: aws login --profile syncright' }
  return (("$names" -split '\s+') -contains $ClusterName)
}

function Get-ZoneId {
  $id = aws route53 list-hosted-zones-by-name --dns-name $Zone --query 'HostedZones[0].Id' --output text --profile $AwsProfile --region $Region
  if ($LASTEXITCODE -ne 0 -or -not "$id".Trim()) { throw "Could not find the Route 53 zone $Zone." }
  return "$id".Trim()
}

# Names of the zone's records of the given types (for example "Type=='A' || Type=='TXT'").
function Get-RecordNames([string]$ZoneId, [string]$TypeFilter) {
  $out = aws route53 list-resource-record-sets --hosted-zone-id $ZoneId --query "ResourceRecordSets[?$TypeFilter].Name" --output text --profile $AwsProfile --region $Region
  if ($LASTEXITCODE -ne 0) { throw 'aws route53 list-resource-record-sets failed.' }
  return "$out".Trim()
}

function Test-ContextExists {
  $contexts = kubectl config get-contexts -o name
  return (@($contexts) -contains $Context)
}

function Assert-AccountAndIp {
  Write-Step 'Account and IP'
  $tfvarsPath = Join-Path $Cluster1 'terraform.tfvars'
  if (-not (Test-Path $tfvarsPath)) { throw "Missing $tfvarsPath (copy it from terraform.tfvars.example)." }
  $tfvars = Get-Content $tfvarsPath -Raw
  if ($tfvars -notmatch 'account_id\s*=\s*"(\d{12})"') { throw 'No account_id found in 1-cluster terraform.tfvars.' }
  $wanted = $Matches[1]
  $actual = aws sts get-caller-identity --profile $TfProfile --region $Region --query Account --output text
  if ($LASTEXITCODE -ne 0) { throw 'Not signed in. Run: aws login --profile syncright' }
  if ("$actual".Trim() -ne $wanted) { throw 'The signed-in account is not the account_id in terraform.tfvars. Stopping.' }
  Write-Ok 'signed-in account matches terraform.tfvars'
  $ip = (Invoke-RestMethod -Uri 'https://checkip.amazonaws.com').Trim()
  # Drop comments first, so a commented-out entry does not count.
  $settings = $tfvars -replace '(?s)/\*.*?\*/', '' -replace '(?m)(#|//).*$', ''
  $mine = [regex]::Escape("`"$ip/32`"")
  $apiList = [regex]::Match($settings, '(?sm)^\s*api_allowed_cidrs\s*=\s*\[(.*?)\]')
  if (-not $apiList.Success -or $apiList.Groups[1].Value -notmatch $mine) {
    throw 'Your public IP is not in api_allowed_cidrs. Update it in terraform\aws\session\1-cluster\terraform.tfvars, then run start again.'
  }
  Write-Ok 'your public IP is in api_allowed_cidrs'
  # Unset means the site uses the api list, which was just checked.
  $siteList = [regex]::Match($settings, '(?sm)^\s*site_allowed_cidrs\s*=\s*\[(.*?)\]')
  if ($siteList.Success -and $siteList.Groups[1].Value -notmatch $mine -and $siteList.Groups[1].Value -notmatch [regex]::Escape('"0.0.0.0/0"')) {
    Write-Warn 'Your public IP is not listed as a /32 in site_allowed_cidrs. Unless a wider range there covers it, the site will not open from here.'
  }
}

function Test-ClusterHealthy {
  Write-Step 'Cluster checks'
  $ready = @(kubectl --context $Context get nodes --no-headers | Where-Object { $_ -match '\sReady\s' })
  if ($ready.Count -lt 1) { throw 'No Ready node.' }
  Write-Ok "$($ready.Count) node(s) Ready"
  $settled = Wait-Until 'all pods to run' 5 15 {
    # Failed seed pods are left out: Test-Seed reports them, and they must not block the next start.
    $notRunning = kubectl --context $Context get pods -A -l 'app!=seed-admin' -o name `
      --field-selector 'status.phase!=Running,status.phase!=Succeeded'
    if ($LASTEXITCODE -ne 0) { return $false }
    -not "$notRunning".Trim()
  }
  if (-not $settled) { throw 'Some pods are still not Running after 5 minutes: kubectl --context syncright-eks get pods -A' }
  Write-Ok 'all pods Running'
  Invoke-Checked 'CRD check' { kubectl --context $Context get crd gateways.gateway.networking.k8s.io loadbalancerconfigurations.gateway.k8s.aws clustersecretstores.external-secrets.io -o name }
  $podLimit = kubectl --context $Context get nodes -o 'jsonpath={.items[0].status.allocatable.pods}'
  if ("$podLimit".Trim() -eq '110') { Write-Ok 'pod limit 110 (prefix delegation works)' }
  else { Write-Warn "pod limit is $podLimit, expected 110 (prefix delegation did not take effect)" }
}

function Deploy-WithArgoCD {
  Write-Step 'Deploy through the laptop ArgoCD'
  if (-not (Get-Command argocd -ErrorAction SilentlyContinue)) { throw 'argocd CLI not found. Add its folder to PATH first.' }
  Invoke-Checked 'argocd login' { argocd login $ArgoServer --insecure --grpc-web --username admin }
  # Right after the VMs boot the laptop cluster can drop the first request, so retry a few times.
  $added = $false
  for ($i = 1; $i -le 3 -and -not $added; $i++) {
    argocd cluster add $Context --name $Context --upsert --yes
    if ($LASTEXITCODE -eq 0) { $added = $true } else { Write-Warn "cluster add failed (attempt $i of 3), retrying in 30 seconds"; Start-Sleep -Seconds 30 }
  }
  if (-not $added) { throw 'argocd cluster add failed 3 times. Check the laptop cluster on k8s-control: kubectl -n argocd get pods' }
  Invoke-Checked 'argocd app create' { argocd app create -f (Join-Path $RepoRoot 'argocd\syncright-aws-app.yaml') --upsert }
  # Not "argocd app wait --health": it gives up when the Gateway is briefly Degraded while its ALB is built.
  $healthy = Wait-Until 'the app to be Synced and Healthy' 15 20 {
    $json = argocd app get $AppName -o json
    if ($LASTEXITCODE -ne 0) { return $false }
    $app = ($json | Out-String) | ConvertFrom-Json
    ($app.status.sync.status -eq 'Synced' -and $app.status.health.status -eq 'Healthy')
  }
  if (-not $healthy) { throw "The app is not Synced and Healthy after 15 minutes: argocd app get $AppName" }
  Write-Ok 'app Synced and Healthy'
}

function Deploy-WithKubectl {
  Write-Step 'Deploy with kubectl'
  $overlay = Join-Path $RepoRoot 'apps\syncright\overlays\aws'
  Invoke-Checked 'namespace apply' { kubectl --context $Context apply -f (Join-Path $RepoRoot 'apps\syncright\base\namespace.yaml') }
  Invoke-Checked 'server-side dry run' { kubectl --context $Context apply -k $overlay --dry-run=server }
  Invoke-Checked 'overlay apply' { kubectl --context $Context apply -k $overlay }
}

function Wait-ForSite {
  Write-Step 'Load balancer and DNS'
  $programmed = Wait-Until 'the Gateway to be Programmed' 10 20 {
    $status = kubectl --context $Context get gateway syncright -n $Namespace -o "jsonpath={.status.conditions[?(@.type=='Programmed')].status}"
    "$status".Trim() -eq 'True'
  }
  if (-not $programmed) { throw 'The Gateway is not Programmed after 10 minutes: kubectl --context syncright-eks describe gateway syncright -n syncright' }
  Write-Ok 'Gateway Programmed (ALB ready)'
  $zoneId = Get-ZoneId
  $hasRecord = Wait-Until 'ExternalDNS to add the A record' 5 20 { [bool](Get-RecordNames $zoneId "Type=='A'") }
  if (-not $hasRecord) { throw 'No A record after 5 minutes: kubectl --context syncright-eks logs -n external-dns deploy/external-dns --tail=30' }
  Write-Ok "A record for $Zone exists"
}

# The site works without the admin account, so a failed seed only warns, with ArgoCD and with kubectl.
function Test-Seed {
  Write-Step 'Admin seed'
  $script:SeedResult = $null
  $script:SeedSeen = $false
  $script:SeedMissing = $false
  $seedStart = Get-Date
  Wait-Until 'the seed Job to finish' 15 10 {
    # --ignore-not-found: a Job that is not there gives no output and no error.
    $json = kubectl --context $Context get job seed-admin -n $Namespace --ignore-not-found -o json
    if ($LASTEXITCODE -ne 0) { return $false }
    if (-not "$json".Trim()) {
      # Never seen after 90 seconds: it was not deployed. Once seen, a gap is ArgoCD recreating it.
      if (-not $script:SeedSeen -and ((Get-Date) - $seedStart).TotalSeconds -ge 90) { $script:SeedMissing = $true }
      return $script:SeedMissing
    }
    $script:SeedSeen = $true
    $job = ($json | Out-String) | ConvertFrom-Json
    $done = @($job.status.conditions |
      Where-Object { ($_.type -eq 'Complete' -or $_.type -eq 'Failed') -and $_.status -eq 'True' })
    if ($done.Count) { $script:SeedResult = $done[0].type }
    [bool]$script:SeedResult
  } | Out-Null
  if ($script:SeedMissing) {
    Write-Warn 'No seed-admin Job in what was deployed (ArgoCD deploys the main branch; is this change merged?)'
    return
  }
  kubectl --context $Context logs -l app=seed-admin -n $Namespace --prefix --tail=5
  $logs = "kubectl --context $Context logs -l app=seed-admin -n $Namespace --prefix"
  if ($script:SeedResult -eq 'Complete') { Write-Ok 'seed Job finished (its last log lines say what it did)' }
  elseif ($script:SeedResult -eq 'Failed') { Write-Warn "The seed Job failed: $logs" }
  else { Write-Warn "The seed Job did not finish in 15 minutes: $logs" }
}

function Start-Session {
  Assert-AccountAndIp
  if (Get-OpenSessionStart) { Write-Warn 'The log has a start with no stop. If a cluster is still running, run stop first.' }

  Write-Step '1-cluster (billing starts; expect "59 to add" and nothing to change or destroy)'
  $startTime = Get-Date
  terraform "-chdir=$Cluster1" apply
  $code = $LASTEXITCODE
  if (Test-ClusterExists) { Write-Log 'start' $startTime }
  if ($code -ne 0) { throw '1-cluster apply did not finish. If anything was created, run: .\scripts\aws-guard.ps1 stop' }

  Write-Step '2-platform (expect "15 to add")'
  Invoke-Checked '2-platform apply (safe to run start again, or apply 2-platform by hand)' { terraform "-chdir=$Platform" apply }

  Invoke-Checked 'update-kubeconfig' { aws eks update-kubeconfig --name $ClusterName --alias $Context --region $Region --profile $AwsProfile }
  Test-ClusterHealthy
  if ($ArgoCD) { Deploy-WithArgoCD } else { Deploy-WithKubectl }
  Wait-ForSite
  Test-Seed

  Write-Step 'Session running'
  Write-Host " Open https://$Zone (the first lookup can take a minute)."
  Write-Host " End the session with: .\scripts\aws-guard.ps1 stop$(if ($ArgoCD) { ' -ArgoCD' })"
}

function Stop-Session {
  $clusterUp = Test-ClusterExists
  if ($clusterUp) {
    if (-not (Test-ContextExists)) {
      Invoke-Checked 'update-kubeconfig' { aws eks update-kubeconfig --name $ClusterName --alias $Context --region $Region --profile $AwsProfile }
    }

    if ($ArgoCD) {
      Write-Step 'ArgoCD lets go of the app (objects stay in place)'
      if (-not (Get-Command argocd -ErrorAction SilentlyContinue)) { throw 'argocd CLI not found. Add its folder to PATH first.' }
      # Log in again: the token from start may have expired.
      argocd login $ArgoServer --insecure --grpc-web --username admin
      if ($LASTEXITCODE -ne 0) {
        Write-Warn 'Could not log in to ArgoCD: the VMs are off, ArgoCD is not ready, or the password was wrong.'
        Write-Warn "Only continue if ArgoCD is really down: a running ArgoCD would recreate what is deleted next. Then run later: argocd app delete $AppName --cascade=false --yes"
        if (-not (Confirm-Continue 'Is ArgoCD down, and should the teardown continue without it?')) { return }
      } else {
        $apps = argocd app list -o name
        if ($LASTEXITCODE -ne 0) { throw 'argocd app list failed, so it is unknown whether ArgoCD still manages the app. Stopping before any delete.' }
        if (@($apps) -match "(^|/)$([regex]::Escape($AppName))$") {
          Invoke-Checked 'argocd app delete' { argocd app delete $AppName --cascade=false --yes }
          Write-Ok "Application $AppName deleted, deployed objects kept"
        } else {
          Write-Ok "ArgoCD has no $AppName Application"
        }
      }
    }

    Write-Step 'Delete the Gateway, the GatewayClass, then the namespace'
    kubectl --context $Context get crd gateways.gateway.networking.k8s.io -o name | Out-Null
    if ($LASTEXITCODE -eq 0) {
      Invoke-Checked 'Gateway delete' { kubectl --context $Context delete gateway --all -n $Namespace --ignore-not-found }
      Invoke-Checked 'GatewayClass delete' { kubectl --context $Context delete gatewayclass aws-alb --ignore-not-found }
    } else {
      Write-Warn 'No Gateway API CRDs (2-platform did not get that far), so there is no Gateway or load balancer to delete.'
    }
    Invoke-Checked 'namespace delete' { kubectl --context $Context delete namespace $Namespace --ignore-not-found }

    $volumeGone = Wait-Until 'the EBS volume to be deleted' 10 15 {
      $pvs = kubectl --context $Context get pv -o name
      if ($LASTEXITCODE -ne 0) { return $false }
      -not "$pvs".Trim()
    }
    if (-not $volumeGone) {
      throw 'A PersistentVolume is still there after 10 minutes. Not destroying, or its EBS volume would be left billing: kubectl --context syncright-eks describe pv'
    }
    Write-Ok 'EBS volume deleted'

    $zoneId = Get-ZoneId
    $recordsGone = Wait-Until 'ExternalDNS to remove the A and TXT records' 5 20 { -not (Get-RecordNames $zoneId "Type=='A' || Type=='TXT'") }
    if ($recordsGone) { Write-Ok 'DNS records removed' }
    elseif (-not (Confirm-Continue 'The A/TXT records are still in Route 53 (free, but they point at nothing). Continue?')) { return }

    if ($ArgoCD) {
      Write-Step 'Remove the cluster from ArgoCD'
      argocd cluster rm $Context --yes
      if ($LASTEXITCODE -eq 0) { Write-Ok 'cluster removed from ArgoCD' }
      else { Write-Warn "argocd cluster rm failed. Run it once the VMs are up: argocd cluster rm $Context --yes" }
    }
  } else {
    Write-Warn 'No EKS cluster found; skipping the Kubernetes steps.'
  }

  Write-Step '2-platform destroy (expect only "to destroy")'
  terraform "-chdir=$Platform" destroy
  if ($LASTEXITCODE -ne 0) {
    Write-Warn '2-platform destroy failed. It creates nothing in AWS, so 1-cluster can still be destroyed once the steps above are done.'
    if (-not (Confirm-Continue 'Destroy 1-cluster anyway?')) { return }
  }

  Write-Step '1-cluster destroy (expect "59 to destroy")'
  Invoke-Checked '1-cluster destroy' { terraform "-chdir=$Cluster1" destroy }

  if (Test-ContextExists) { Invoke-Checked 'delete-context' { kubectl config delete-context $Context } }

  $open = Get-OpenSessionStart
  $stopTime = Get-Date
  if ($open) {
    Write-Log 'stop' $stopTime
    $hours = ($stopTime.ToUniversalTime() - $open).TotalHours
    Write-Ok ("session lasted {0:N2} hours, about `${1:N2}" -f $hours, ($hours * $HourlyCost))
  }

  Test-Leftovers | Out-Null
}

function Test-Leftovers {
  Write-Step 'Leftover check (all must be empty)'
  $checks = [ordered]@{
    'EKS clusters'        = { aws eks list-clusters --profile $AwsProfile --region $Region --query clusters --output text }
    'EC2 instances'       = { aws ec2 describe-instances --profile $AwsProfile --region $Region --filters Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].InstanceId' --output text }
    'load balancers'      = { aws elbv2 describe-load-balancers --profile $AwsProfile --region $Region --query 'LoadBalancers[].LoadBalancerName' --output text }
    'EBS volumes'         = { aws ec2 describe-volumes --profile $AwsProfile --region $Region --query 'Volumes[].VolumeId' --output text }
    'Elastic IPs'         = { aws ec2 describe-addresses --profile $AwsProfile --region $Region --query 'Addresses[].PublicIp' --output text }
    'NAT gateways'        = { aws ec2 describe-nat-gateways --profile $AwsProfile --region $Region --filter Name=state,Values=pending,available --query 'NatGateways[].NatGatewayId' --output text }
    'session VPCs'        = { aws ec2 describe-vpcs --profile $AwsProfile --region $Region --filters Name=tag:Stack,Values=session --query 'Vpcs[].VpcId' --output text }
  }
  $clean = $true
  foreach ($name in $checks.Keys) {
    $out = & $checks[$name]
    if ($LASTEXITCODE -ne 0) { Write-Warn "$name check failed to run"; $clean = $false }
    elseif ("$out".Trim()) { Write-Warn "$name left: $("$out".Trim())"; $clean = $false }
    else { Write-Ok "no $name" }
  }
  $zoneId = Get-ZoneId
  $records = Get-RecordNames $zoneId "Type=='A' || Type=='TXT'"
  if ($records) { Write-Warn "Route 53 A/TXT records left: $records"; $clean = $false } else { Write-Ok 'no app DNS records' }
  if ($clean) { Write-Host "`n Nothing is left billing." -ForegroundColor Green }
  else { Write-Host "`n Something is left: see the warnings above." -ForegroundColor Yellow }
  return $clean
}

function Show-Hours {
  if (-not (Test-Path $LogFile)) { Write-Host 'No sessions logged yet.'; return }
  $total = 0.0; $count = 0; $start = $null
  foreach ($line in Get-Content $LogFile) {
    if ($line -match '^start (.+)$') { $start = [datetime]::Parse($Matches[1]).ToUniversalTime() }
    elseif ($line -match '^stop (.+)$' -and $start) {
      $total += ([datetime]::Parse($Matches[1]).ToUniversalTime() - $start).TotalHours; $count++; $start = $null
    }
  }
  Write-Host ("{0} finished session(s), {1:N2} hours, about `${2:N2} at `${3}/hour" -f $count, $total, ($total * $HourlyCost), $HourlyCost)
  if ($start) { Write-Warn ("a session started at {0:u} has no stop logged" -f $start) }
}

Push-Location $RepoRoot
try {
  switch ($Action) {
    'start' { Start-Session }
    'stop'  { Stop-Session }
    'check' { if (-not (Test-Leftovers)) { exit 1 } }
    'hours' { Show-Hours }
  }
} finally {
  Pop-Location
}
