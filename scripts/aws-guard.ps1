# Owner: Pratik Pokhrel
# Date Created: 2026/12/29
# Last Date Modified: 2026/12/31
# Description: runs an AWS work session for Sync-Right (start, stop, ip, leftover check, hours log)

<#
.SYNOPSIS
  Runs an AWS work session for Sync-Right on EKS.

.DESCRIPTION
  start  Checks the AWS account, the SSH keys and that no IP list is left in 1-cluster's tfvars,
         detects the caller's public IPv4 (two lookups must agree; if not, it offers the addresses
         in terraform\aws\session\access.tfvars or stops), applies 0-network, checks that the NAT
         gateway is available and that both private subnets route through it, then applies
         1-cluster and 2-platform (Terraform shows each plan and asks before applying). The IP goes
         to Terraform with -var and is never written to a file by this script. Then it writes the
         syncright-eks kubeconfig context, checks the cluster, deploys the app (through the laptop
         ArgoCD with -ArgoCD, otherwise with kubectl), waits for the load balancer and DNS record,
         writes the session SSH config (bastion and node) and waits for the admin seed Job.
  stop   First checks that the caller's IP is still allowed (the teardown needs the cluster API)
         and stops before deleting anything if it is not. Then lets ArgoCD go of the app
         (-ArgoCD), deletes the Gateway, the GatewayClass and the namespace in that order, waits
         until the EBS volume and the DNS records are gone, removes the cluster from ArgoCD
         (-ArgoCD), destroys 2-platform, 1-cluster, then 0-network (Terraform asks before each;
         0-network only once 1-cluster's state is empty), removes the kubeconfig context and the
         session SSH files, and runs the leftover check.
  ip     After the caller's IP changed mid-session: detects it again and re-applies 0-network and
         1-cluster, which update the bastion, API and site address lists, then writes the session
         SSH config again. Only for a session that start created.
  check  Runs the leftover check only.
  hours  Totals the logged session hours and a rough cost.

  Run it from Windows PowerShell; it finds the repo root by itself. Sessions are logged to
  logs/aws-sessions.log, which is gitignored. The script never answers Terraform's prompts: read
  each plan's "Plan:" line before typing yes.

.EXAMPLE
  .\scripts\aws-guard.ps1 start -ArgoCD
.EXAMPLE
  .\scripts\aws-guard.ps1 stop -ArgoCD
.EXAMPLE
  .\scripts\aws-guard.ps1 ip
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true, Position = 0)]
  [ValidateSet('start', 'stop', 'ip', 'check', 'hours')]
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
$HourlyCost  = 0.34            # rough USD per session hour: cluster, node, NAT gateway and its IP, bastion, load balancer

$RepoRoot   = Split-Path -Parent $PSScriptRoot
$Network    = Join-Path $RepoRoot 'terraform\aws\session\0-network'
$Cluster1   = Join-Path $RepoRoot 'terraform\aws\session\1-cluster'
$Platform   = Join-Path $RepoRoot 'terraform\aws\session\2-platform'
$AccessFile = Join-Path $RepoRoot 'terraform\aws\session\access.tfvars'  # gitignored; the IP fallback
$LogFile    = Join-Path $RepoRoot 'logs\aws-sessions.log'

# SSH: the keys are made once with ssh-keygen and never leave this PC. The session files hold this
# session's addresses only, sit outside the repo and are deleted by stop.
$SshDir         = Join-Path $HOME '.ssh'
$BastionKeyName = "$ClusterName-bastion"
$NodeKeyName    = "$ClusterName-node"
$SshConfig      = Join-Path $SshDir "$ClusterName-session"
$KnownHostsName = "$ClusterName-session-known_hosts"
$KnownHosts     = Join-Path $SshDir $KnownHostsName

# Arguments that give Terraform the allowed addresses (0-network and 1-cluster only). Set by Set-TfVarArgs.
$script:DetectedIp = $null
$script:TfVarArgs  = @()

function Write-Step([string]$Text) { Write-Host "`n== $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text)   { Write-Host " [OK] $Text" -ForegroundColor Green }
function Write-Warn([string]$Text) { Write-Host " [WARN] $Text" -ForegroundColor Yellow }

# Runs a native command and stops the script when it exits non-zero.
function Invoke-Checked([string]$What, [scriptblock]$Command) {
  & $Command
  if ($LASTEXITCODE -ne 0) { throw "$What failed (exit code $LASTEXITCODE)." }
}

# Only the full word yes continues, as at Terraform's prompts. Anything else, y included, stops.
function Confirm-Continue([string]$Question) {
  $answer = Read-Host "$Question Type yes to continue"
  if ("$answer".Trim() -eq 'yes') { return $true }
  Write-Warn "Answer was not yes, so the script stops here."
  return $false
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

# Settings from a tfvars file with comments removed, so a commented-out entry does not count.
function Get-TfvarsSettings([string]$Path) {
  if (-not (Test-Path $Path)) { return '' }
  return ((Get-Content $Path -Raw) -replace '(?s)/\*.*?\*/', '' -replace '(?m)(#|//).*$', '')
}

# True for a public IPv4 address: not private, CGNAT, loopback, link-local, documentation or reserved.
function Test-PublicIPv4([string]$Ip) {
  if ($Ip -notmatch '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\z') { return $false }
  $octets = @([long]$Matches[1], [long]$Matches[2], [long]$Matches[3], [long]$Matches[4])
  if (@($octets | Where-Object { $_ -gt 255 }).Count) { return $false }
  $number = $octets[0] * 16777216 + $octets[1] * 65536 + $octets[2] * 256 + $octets[3]
  $blocked = '0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16', '172.16.0.0/12',
    '192.0.0.0/24', '192.0.2.0/24', '192.168.0.0/16', '198.18.0.0/15', '198.51.100.0/24', '203.0.113.0/24',
    '224.0.0.0/3'
  foreach ($cidr in $blocked) {
    $base, $bits = $cidr -split '/'
    $b = [long[]]($base -split '\.')
    $start = $b[0] * 16777216 + $b[1] * 65536 + $b[2] * 256 + $b[3]
    if ($number -ge $start -and $number -lt $start + [math]::Pow(2, 32 - [int]$bits)) { return $false }
  }
  return $true
}

# The caller's public IPv4, or $null when a lookup fails, the two disagree (CGNAT pools or a proxy can
# do that) or the answer is not a public IPv4. Never printed.
function Get-PublicIp {
  $answers = @()
  foreach ($uri in 'https://checkip.amazonaws.com', 'https://api.ipify.org') {
    try { $answers += "$(Invoke-RestMethod -Uri $uri -TimeoutSec 10)".Trim() } catch { return $null }
  }
  if ($answers[0] -ne $answers[1]) { return $null }
  if (-not (Test-PublicIPv4 $answers[0])) { return $null }
  return $answers[0]
}

# The arguments that hand Terraform the allowed addresses: the detected IP (-var, never a file) and the
# gitignored access.tfvars if it exists. Only 0-network and 1-cluster declare these variables.
function Set-TfVarArgs {
  $script:TfVarArgs = @()
  if ($script:DetectedIp) { $script:TfVarArgs += "-var=detected_ip=$($script:DetectedIp)" }
  if (Test-Path $AccessFile) { $script:TfVarArgs += "-var-file=$AccessFile" }
}

function Assert-AccountAndIp {
  Write-Step 'Account, keys and IP'
  foreach ($dir in $Network, $Cluster1, $Platform) {
    if (-not (Test-Path (Join-Path $dir 'terraform.tfvars'))) { throw "Missing $(Join-Path $dir 'terraform.tfvars') (copy it from terraform.tfvars.example)." }
    # Checked before anything is applied, so a folder that was never initialised cannot stop a session halfway.
    if (-not (Test-Path (Join-Path $dir '.terraform'))) { throw "$(Split-Path -Leaf $dir) is not initialised: run terraform -chdir=`"$dir`" init once." }
  }
  $cluster1Settings = Get-TfvarsSettings (Join-Path $Cluster1 'terraform.tfvars')
  if ($cluster1Settings -notmatch 'account_id\s*=\s*"(\d{12})"') { throw 'No account_id found in 1-cluster terraform.tfvars.' }
  $wanted = $Matches[1]
  if ((Get-TfvarsSettings (Join-Path $Network 'terraform.tfvars')) -notmatch "account_id\s*=\s*`"$wanted`"") {
    throw 'The account_id in 0-network terraform.tfvars is missing or not the one in 1-cluster. Stopping.'
  }
  $actual = aws sts get-caller-identity --profile $TfProfile --region $Region --query Account --output text
  if ($LASTEXITCODE -ne 0) { throw 'Not signed in. Run: aws login --profile syncright' }
  if ("$actual".Trim() -ne $wanted) { throw 'The signed-in account is not the account_id in terraform.tfvars. Stopping.' }
  Write-Ok 'signed-in account matches terraform.tfvars'

  # Only checks that the files exist; never reads a private key.
  foreach ($key in $BastionKeyName, $NodeKeyName) {
    $path = Join-Path $SshDir $key
    if (-not (Test-Path $path) -or -not (Test-Path "$path.pub")) {
      throw "SSH key $path (and .pub) not found. Make it once with: ssh-keygen -t ed25519 -f `"$path`""
    }
  }
  Write-Ok 'SSH keys found (only their public halves go to AWS)'

  # One place for the IP lists, so a stale address cannot hide in 1-cluster's tfvars.
  if ($cluster1Settings -match '(?m)^\s*(api|site)_allowed_cidrs\s*=') {
    throw 'api_allowed_cidrs or site_allowed_cidrs is still in 1-cluster\terraform.tfvars. Move it to terraform\aws\session\access.tfvars (see access.tfvars.example), then run again.'
  }

  $access = Get-TfvarsSettings $AccessFile
  $script:DetectedIp = Get-PublicIp
  if ($script:DetectedIp) {
    Write-Ok 'public IP detected (two lookups agree); it goes to Terraform with -var and is not saved'
    $siteList = [regex]::Match($access, '(?sm)^\s*site_allowed_cidrs\s*=\s*\[(.*?)\]')
    $mine = [regex]::Escape("`"$($script:DetectedIp)/32`"")
    if ($siteList.Success -and $siteList.Groups[1].Value -notmatch $mine -and $siteList.Groups[1].Value -notmatch [regex]::Escape('"0.0.0.0/0"')) {
      Write-Warn 'site_allowed_cidrs in access.tfvars does not list your IP as a /32. Unless a wider range there covers it, the site will not open from here.'
    }
  } else {
    Write-Warn 'Could not detect your public IP: a lookup failed, the two lookups disagreed, or the answer was not a public IPv4.'
    $apiList = [regex]::Match($access, '(?sm)^\s*api_allowed_cidrs\s*=\s*\[(.*?)\]')
    if (-not $apiList.Success -or $apiList.Groups[1].Value -notmatch '/32') {
      throw 'Put your public IP as x.x.x.x/32 in api_allowed_cidrs in terraform\aws\session\access.tfvars (see access.tfvars.example; https://checkip.amazonaws.com shows it), then run again.'
    }
    if (-not (Confirm-Continue 'Use only the addresses in access.tfvars? Say yes only if your current IP is in it')) { throw 'Stopped. Update access.tfvars, then run again.' }
  }
  Set-TfVarArgs
}

# True if the Terraform folder's state holds any resource.
function Test-StateHasResources([string]$Dir) {
  if (-not (Test-Path (Join-Path $Dir 'terraform.tfstate'))) { return $false }
  $list = terraform "-chdir=$Dir" state list
  if ($LASTEXITCODE -ne 0) { throw "terraform state list failed in $Dir." }
  return [bool]"$list".Trim()
}

# The node pulls its images through the NAT gateway, and a node that boots without that route never
# joins (EKS gives up after about 20 minutes). So check it before paying for the cluster.
function Test-Network {
  Write-Step 'Network checks (before the cluster is created)'
  $vpcId = terraform "-chdir=$Network" output -raw vpc_id
  if ($LASTEXITCODE -ne 0) { throw 'No vpc_id output in 0-network.' }
  $natId = terraform "-chdir=$Network" output -raw nat_gateway_id
  if ($LASTEXITCODE -ne 0) { throw 'No nat_gateway_id output in 0-network.' }
  $natReady = Wait-Until 'the NAT gateway to be available' 5 15 {
    $state = aws ec2 describe-nat-gateways --nat-gateway-ids $natId --query 'NatGateways[0].State' --output text --profile $AwsProfile --region $Region
    "$state".Trim() -eq 'available'
  }
  if (-not $natReady) { throw 'The NAT gateway is not available after 5 minutes. Not creating the cluster, whose node could not join. Run stop to remove 0-network.' }
  Write-Ok 'NAT gateway available'
  $private = aws ec2 describe-subnets --profile $AwsProfile --region $Region --filters "Name=vpc-id,Values=$vpcId" 'Name=tag:kubernetes.io/role/internal-elb,Values=1' --query 'Subnets[].SubnetId' --output text
  if ($LASTEXITCODE -ne 0) { throw 'aws ec2 describe-subnets failed.' }
  $routed = aws ec2 describe-route-tables --profile $AwsProfile --region $Region --filters "Name=vpc-id,Values=$vpcId" "Name=route.nat-gateway-id,Values=$natId" --query 'RouteTables[].Associations[].SubnetId' --output text
  if ($LASTEXITCODE -ne 0) { throw 'aws ec2 describe-route-tables failed.' }
  $privateIds = @("$private".Trim() -split '\s+' | Where-Object { $_ })
  $routedIds = @("$routed".Trim() -split '\s+' | Where-Object { $_ })
  $missing = @($privateIds | Where-Object { $routedIds -notcontains $_ })
  if ($privateIds.Count -lt 2 -or $missing.Count) { throw 'Not every private subnet routes through the NAT gateway. Not creating the cluster. Run stop to remove 0-network.' }
  Write-Ok 'both private subnets route to the internet through it'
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

# The session SSH config: "ssh -F <it> node" jumps through the bastion with each host's own key (ssh -J
# with two keys is unreliable on Windows). The host keys go to a session-only known_hosts file, because
# every session brings new hosts on addresses AWS hands out again.
function Write-SshConfig {
  Write-Step 'SSH through the bastion'
  $bastionIp = terraform "-chdir=$Network" output -raw bastion_public_ip
  $bastionCode = $LASTEXITCODE
  $bastionId = terraform "-chdir=$Network" output -raw bastion_instance_id
  $bastionIdCode = $LASTEXITCODE
  $nodeIp = kubectl --context $Context get nodes -o "jsonpath={.items[0].status.addresses[?(@.type=='InternalIP')].address}"
  if ($bastionCode -ne 0 -or $bastionIdCode -ne 0 -or $LASTEXITCODE -ne 0 -or -not "$bastionIp".Trim() -or -not "$nodeIp".Trim()) {
    Write-Warn 'Could not read the bastion or node address, so no session SSH config was written.'
    return
  }
  if (-not (Test-Path $SshDir)) { New-Item -ItemType Directory -Path $SshDir | Out-Null }
  if (Test-Path $KnownHosts) { Remove-Item $KnownHosts }
  $lines = @(
    '# Written by scripts/aws-guard.ps1 start and deleted by stop. New addresses every session.'
    'Host bastion'
    "  HostName $("$bastionIp".Trim())"
    '  User ec2-user'
    "  IdentityFile ~/.ssh/$BastionKeyName"
    '  IdentitiesOnly yes'
    "  UserKnownHostsFile ~/.ssh/$KnownHostsName"
    '  StrictHostKeyChecking accept-new'
    ''
    'Host node'
    "  HostName $("$nodeIp".Trim())"
    '  User ec2-user'
    "  IdentityFile ~/.ssh/$NodeKeyName"
    '  IdentitiesOnly yes'
    "  UserKnownHostsFile ~/.ssh/$KnownHostsName"
    '  StrictHostKeyChecking accept-new'
    '  ProxyJump bastion'
  )
  Set-Content -Path $SshConfig -Value $lines -Encoding ascii
  Write-Ok "session SSH config written to $SshConfig"
  Write-Host "    Node:    ssh -F `"$SshConfig`" node"
  Write-Host "    Bastion: ssh -F `"$SshConfig`" bastion"
  Write-Host "    If SSH fails (key or IP): aws ssm start-session --target $("$bastionId".Trim()) --profile $AwsProfile --region $Region"
  Write-Host '    The node address changes if the node is replaced; start or ip writes it again.'
}

function Remove-SshConfig {
  foreach ($file in $SshConfig, $KnownHosts) { if (Test-Path $file) { Remove-Item $file } }
  Write-Ok 'session SSH config and known_hosts removed'
}

# After the caller's IP changed mid-session: the bastion, API and site lists get the new address.
function Update-Ip {
  Assert-AccountAndIp
  $tfArgs = $script:TfVarArgs
  # Without a running session these applies would create billed resources, with no checks and no log entry.
  if (-not (Test-StateHasResources $Network) -or -not (Test-StateHasResources $Cluster1)) {
    throw 'No running session: ip only updates a session that start created. Run start.'
  }
  # The state can outlive the cluster (a failed start or destroy), and the apply would then build a new one.
  if (-not (Test-ClusterExists)) {
    throw 'The EKS cluster does not exist, so there is nothing to update and ip would create it. Run stop to clean up, then start.'
  }
  Write-Step '0-network: new allowed address for the bastion (expect only the bastion security group to change)'
  Invoke-Checked '0-network apply' { terraform "-chdir=$Network" apply @tfArgs }
  Write-Step '1-cluster: new allowed address for the API and the site (expect only the endpoint and syncright-alb to change)'
  Write-Warn 'If this plan also replaces the node or updates add-ons (newer versions came out), the app restarts. Answer no if that is not wanted now.'
  Invoke-Checked '1-cluster apply' { terraform "-chdir=$Cluster1" apply @tfArgs }
  Write-Ok 'allowed addresses updated'
  # The apply may have replaced the node or the bastion, so their addresses can be new.
  Write-SshConfig
}

# The teardown deletes through the cluster API, which answers only the allowed addresses. Checked before
# anything is deleted, so a changed IP cannot leave a half-finished teardown.
function Assert-IpStillAllowed {
  Write-Step 'Your IP (checked before anything is deleted)'
  $script:DetectedIp = Get-PublicIp
  Set-TfVarArgs
  # Asks the AWS API, which the allowed addresses do not limit. State can be left over after the cluster is
  # gone, and telling the user to run ip then would be wrong.
  if (-not (Test-ClusterExists)) {
    Write-Ok 'no EKS cluster, so the teardown does not need the cluster API'
    return
  }
  # All outputs at once: an empty state gives {} instead of an error.
  $json = terraform "-chdir=$Cluster1" output -json
  if ($LASTEXITCODE -ne 0) { throw 'terraform output failed in 1-cluster.' }
  $outputs = ($json | Out-String) | ConvertFrom-Json
  if (-not $outputs.api_allowed_cidrs) {
    if (-not (Test-StateHasResources $Cluster1)) {
      Write-Ok 'no cluster in 1-cluster state, so the teardown does not need the cluster API'
      return
    }
    # A half-finished destroy can drop the output while resources, the cluster among them, remain.
    Write-Warn '1-cluster still has resources but no api_allowed_cidrs output, so your IP cannot be compared.'
    if (-not (Confirm-Continue 'Is your IP still the one the session started with?')) {
      throw 'Stopped before deleting anything. If your IP changed: run .\scripts\aws-guard.ps1 ip, then stop again.'
    }
    return
  }
  $allowed = @($outputs.api_allowed_cidrs.value)
  if (-not $script:DetectedIp) {
    Write-Warn 'Could not detect your public IP.'
    if (-not (Confirm-Continue 'Is your IP still the one the session started with?')) {
      throw 'Stopped before deleting anything. If your IP changed: put it in access.tfvars if detection keeps failing, run .\scripts\aws-guard.ps1 ip, then stop again.'
    }
    return
  }
  if ($allowed -contains "$($script:DetectedIp)/32") { Write-Ok 'your public IP is still allowed' }
  else { throw 'Your public IP changed since start, so the cluster API would refuse the teardown. Nothing was deleted. Run .\scripts\aws-guard.ps1 ip, then stop again.' }
}

function Start-Session {
  Assert-AccountAndIp
  $tfArgs = $script:TfVarArgs
  $openStart = Get-OpenSessionStart
  if ($openStart) { Write-Warn 'The log has a start with no stop. If a session is still running, run stop first.' }

  Write-Step '0-network (billing starts: NAT gateway and bastion; expect about 26 to add, nothing to change or destroy)'
  $startTime = Get-Date
  terraform "-chdir=$Network" apply @tfArgs
  $code = $LASTEXITCODE
  if (-not $openStart -and (Test-StateHasResources $Network)) { Write-Log 'start' $startTime }
  if ($code -ne 0) { throw '0-network apply did not finish. If anything was created, run: .\scripts\aws-guard.ps1 stop' }
  Test-Network

  Write-Step '1-cluster (expect about 51 to add and nothing to change or destroy)'
  Invoke-Checked '1-cluster apply (run start again, or stop to remove everything)' { terraform "-chdir=$Cluster1" apply @tfArgs }

  Write-Step '2-platform (expect "15 to add")'
  Invoke-Checked '2-platform apply (safe to run start again, or apply 2-platform by hand)' { terraform "-chdir=$Platform" apply }

  Invoke-Checked 'update-kubeconfig' { aws eks update-kubeconfig --name $ClusterName --alias $Context --region $Region --profile $AwsProfile }
  Test-ClusterHealthy
  if ($ArgoCD) { Deploy-WithArgoCD } else { Deploy-WithKubectl }
  Wait-ForSite
  Write-SshConfig
  Test-Seed

  Write-Step 'Session running'
  Write-Host " Open https://$Zone (the first lookup can take a minute)."
  Write-Host " End the session with: .\scripts\aws-guard.ps1 stop$(if ($ArgoCD) { ' -ArgoCD' })"
}

function Stop-Session {
  Assert-IpStillAllowed
  $tfArgs = $script:TfVarArgs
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
        if (-not (Confirm-Continue 'Is ArgoCD down, and should the teardown continue without it?')) {
          Write-Warn 'Stopped. Nothing was deleted. Start ArgoCD (VMs on), then run stop again.'
          return
        }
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
    elseif (-not (Confirm-Continue 'The A/TXT records are still in Route 53 (free, but they point at nothing). Continue?')) {
      Write-Warn 'Stopped. The app is deleted but the cluster still bills: run stop again to finish the teardown.'
      return
    }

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
    if (-not (Confirm-Continue 'Destroy 1-cluster anyway?')) {
      Write-Warn 'Stopped. 1-cluster and 0-network still bill: run stop again to finish the teardown.'
      return
    }
  }

  Write-Step '1-cluster destroy (expect about 51 to destroy)'
  Invoke-Checked '1-cluster destroy' { terraform "-chdir=$Cluster1" destroy @tfArgs }

  if (Test-ContextExists) { Invoke-Checked 'delete-context' { kubectl config delete-context $Context } }

  # 0-network goes last: the cluster's network interfaces sit in its subnets, and without the NAT gateway
  # a still-running node would lose its way out.
  if (Test-StateHasResources $Cluster1) { throw '1-cluster still has resources in its state, so 0-network is not destroyed. Run stop again.' }
  Write-Step '0-network destroy (expect about 26 to destroy)'
  Invoke-Checked '0-network destroy' { terraform "-chdir=$Network" destroy @tfArgs }
  Remove-SshConfig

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
    'session key pairs'   = { aws ec2 describe-key-pairs --profile $AwsProfile --region $Region --filters "Name=key-name,Values=$ClusterName-*" --query 'KeyPairs[].KeyName' --output text }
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
    'ip'    { Update-Ip }
    'check' { if (-not (Test-Leftovers)) { exit 1 } }
    'hours' { Show-Hours }
  }
} finally {
  Pop-Location
}
