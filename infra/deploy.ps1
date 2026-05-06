param(
  [string]$Region = $(if ($env:AWS_REGION) { $env:AWS_REGION } else { "us-east-1" }),
  [string]$Repository = "ecsx-music-api",
  [string]$ImageTag = "latest",
  [string]$ClusterName = "ecsx-music-cluster",
  [string]$ServiceName = "ecsx-music-service",
  [string]$TaskFamily = "ecsx-music-api-task",
  [string]$AlbName = "ecsx-music-alb",
  [string]$TargetGroupName = "ecsx-music-tg",
  [string]$VpcId = "",
  [string[]]$PublicSubnetIds = @(),
  [string]$CertificateArn = "",
  [switch]$SkipFrontend
)

$ErrorActionPreference = "Stop"

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$ProjectRoot = Split-Path -Parent $ScriptRoot
$BackendPath = Join-Path $ProjectRoot "backend"
$FrontendPath = Join-Path $ProjectRoot "frontend"
$TaskTemplatePath = Join-Path $ScriptRoot "task_definition.json"
$TempTaskDefinition = Join-Path $env:TEMP "ecsx-task-definition.json"

function Require-Command {
  param([string]$Name)
  if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
    throw "Required command '$Name' was not found in PATH."
  }
}

function Invoke-Aws {
  param([string[]]$CliArgs)
  $output = & aws @CliArgs 2>&1
  if ($LASTEXITCODE -ne 0) {
    $outputText = ($output | Out-String)
    if ($outputText -match "NoCredentials|Unable to locate credentials") {
      throw "AWS credentials are not configured for this terminal. For AWS Academy, open AWS Details, copy the temporary credentials, and set AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN, and AWS_REGION in this PowerShell session before running deploy.ps1 again.`n`nRaw AWS output:`n$outputText"
    }
    if ($outputText -match "ExpiredToken|security token included in the request is expired") {
      throw "AWS session credentials are expired. Refresh AWS Academy credentials and re-export AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN, and AWS_REGION, then run deploy.ps1 again.`n`nRaw AWS output:`n$outputText"
    }
    throw "AWS CLI failed: aws $($CliArgs -join ' ')`n$output"
  }
  return (($output | Out-String).Trim())
}

function Invoke-AwsJson {
  param([string[]]$CliArgs)
  $text = Invoke-Aws ($CliArgs + @("--output", "json"))
  if ([string]::IsNullOrWhiteSpace($text)) {
    return $null
  }
  if (-not ($text.Trim().StartsWith('{') -or $text.Trim().StartsWith('['))) {
    throw "AWS JSON parsing failed for: aws $($CliArgs -join ' ')`n`nOutput does not appear to be JSON (expected to start with { or [):`n$text"
  }
  try {
    return ($text | ConvertFrom-Json)
  } catch {
    throw "AWS JSON parsing failed for: aws $($CliArgs -join ' ')`n`nOutput was not valid JSON:`n$text`n`nError: $($_.Exception.Message)"
  }
}

function Invoke-AwsText {
  param([string[]]$CliArgs)
  return Invoke-Aws ($CliArgs + @("--output", "text"))
}

function Get-OrCreateSecurityGroup {
  param(
    [string]$GroupName,
    [string]$Description,
    [string]$Vpc
  )

  $existing = Invoke-AwsJson @(
    "ec2","describe-security-groups",
    "--filters", "Name=group-name,Values=$GroupName", "Name=vpc-id,Values=$Vpc",
    "--region", $Region
  )

  if ($existing.SecurityGroups.Count -gt 0) {
    return $existing.SecurityGroups[0].GroupId
  }

  $created = Invoke-AwsText @(
    "ec2","create-security-group",
    "--group-name", $GroupName,
    "--description", $Description,
    "--vpc-id", $Vpc,
    "--region", $Region,
    "--tag-specifications", "ResourceType=security-group,Tags=[{Key=Name,Value=$GroupName}]",
    "--query", "GroupId"
  )

  return (($created -split '\\s+')[0]).Trim()
}

function Update-FrontendConfig {
  param(
    [string]$ApiBaseUrl,
    [string]$FrontendTitle
  )

  $configPath = Join-Path $FrontendPath "config.js"
  $content = Get-Content -Raw -Path $configPath
  $content = $content -replace 'API_BASE_URL:\s*"[^"]*"', "API_BASE_URL: `"$ApiBaseUrl`""
  $content = $content -replace 'APP_TITLE:\s*"[^"]*"', "APP_TITLE: `"$FrontendTitle`""
  $content = $content -replace 'ALLOW_HTTP_API:\s*(true|false)', 'ALLOW_HTTP_API: true'

  Set-Content -Path $configPath -Value $content -Encoding utf8
}

Require-Command aws
Require-Command docker

if (-not (Test-Path $BackendPath)) {
  throw "Backend folder not found at $BackendPath"
}

if (-not (Test-Path $FrontendPath)) {
  throw "Frontend folder not found at $FrontendPath"
}

if (-not (Test-Path $TaskTemplatePath)) {
  throw "Task definition template not found at $TaskTemplatePath"
}

$AccountId = (Invoke-AwsText @("sts","get-caller-identity","--query","Account","--region",$Region)).Trim()
if ([string]::IsNullOrWhiteSpace($AccountId) -or $AccountId -eq "None") {
  throw "Unable to determine AWS account ID. Check AWS CLI credentials."
}

$FrontendBucket = "ecsx-frontend-$AccountId-$Region"
$FrontendUrl = "http://$FrontendBucket.s3-website-$Region.amazonaws.com"
$ImageUri = "${AccountId}.dkr.ecr.${Region}.amazonaws.com/${Repository}:${ImageTag}"

Write-Host "Using AWS account $AccountId in region $Region"

try {
  [void](Invoke-AwsJson @("iam","get-role","--role-name","LabRole","--region",$Region))
} catch {
  throw "LabRole was not found. This deployment expects the AWS Academy pre-created LabRole."
}

try {
  [void](Invoke-AwsJson @("ecr","describe-repositories","--repository-names",$Repository,"--region",$Region))
} catch {
  [void](Invoke-AwsJson @("ecr","create-repository","--repository-name",$Repository,"--region",$Region))
}

Write-Host "Building and pushing container image $ImageUri"
$password = Invoke-AwsText @("ecr","get-login-password","--region",$Region)
$password | docker login --username AWS --password-stdin "$AccountId.dkr.ecr.$Region.amazonaws.com" | Out-Null
docker build -t "${Repository}:${ImageTag}" $BackendPath | Out-Null
docker tag "${Repository}:${ImageTag}" $ImageUri | Out-Null
docker push $ImageUri | Out-Null

if (-not $VpcId) {
  $VpcId = (Invoke-AwsText @("ec2","describe-vpcs","--filters","Name=isDefault,Values=true","--query","Vpcs[0].VpcId","--region",$Region)).Trim()
}

if ([string]::IsNullOrWhiteSpace($VpcId) -or $VpcId -eq "None") {
  throw "Default VPC was not found. Create or pass -VpcId."
}

if (-not $PublicSubnetIds -or $PublicSubnetIds.Count -lt 2) {
  $subnetText = Invoke-AwsText @(
    "ec2","describe-subnets",
    "--filters", "Name=vpc-id,Values=$VpcId", "Name=map-public-ip-on-launch,Values=true",
    "--query", "Subnets[?State=='available'].SubnetId",
    "--region", $Region
  )
  $PublicSubnetIds = @($subnetText -split '\t|\r?\n' | Where-Object { $_ -and $_ -ne "None" })
}

if ($PublicSubnetIds.Count -lt 2) {
  throw "At least two public subnets are required for the load balancer and ECS service."
}

$albSg = Get-OrCreateSecurityGroup -GroupName "ecsx-music-alb-sg" -Description "Security group for ECS ALB" -Vpc $VpcId
$taskSg = Get-OrCreateSecurityGroup -GroupName "ecsx-music-task-sg" -Description "Security group for ECS tasks" -Vpc $VpcId

try { [void](Invoke-AwsJson @("ec2","authorize-security-group-ingress","--group-id",$albSg,"--protocol","tcp","--port","80","--cidr","0.0.0.0/0","--region",$Region)) } catch { }
if ($CertificateArn) {
  try { [void](Invoke-AwsJson @("ec2","authorize-security-group-ingress","--group-id",$albSg,"--protocol","tcp","--port","443","--cidr","0.0.0.0/0","--region",$Region)) } catch { }
}
try { [void](Invoke-AwsJson @("ec2","authorize-security-group-ingress","--group-id",$taskSg,"--protocol","tcp","--port","80","--source-group",$albSg,"--region",$Region)) } catch { }

$alb = $null
try { $alb = Invoke-AwsJson @("elbv2","describe-load-balancers","--names",$AlbName,"--region",$Region) } catch { }
if (-not $alb -or -not $alb.LoadBalancers) {
  $loadBalancerArgs = @(
    "elbv2","create-load-balancer",
    "--name", $AlbName,
    "--type", "application",
    "--scheme", "internet-facing",
    "--security-groups", $albSg,
    "--subnets"
  )
  $loadBalancerArgs += $PublicSubnetIds
  $loadBalancerArgs += @("--region", $Region)
  $alb = Invoke-AwsJson $loadBalancerArgs
}

$albArn = $alb.LoadBalancers[0].LoadBalancerArn
$albDns = $alb.LoadBalancers[0].DNSName

$tg = $null
try { $tg = Invoke-AwsJson @("elbv2","describe-target-groups","--names",$TargetGroupName,"--region",$Region) } catch { }
if (-not $tg -or -not $tg.TargetGroups) {
  $tg = Invoke-AwsJson @(
    "elbv2","create-target-group",
    "--name", $TargetGroupName,
    "--protocol", "HTTP",
    "--port", "80",
    "--target-type", "ip",
    "--vpc-id", $VpcId,
    "--health-check-path", "/api/health",
    "--region", $Region
  )
}

$tgArn = $tg.TargetGroups[0].TargetGroupArn

$listeners = $null
try { $listeners = Invoke-AwsJson @("elbv2","describe-listeners","--load-balancer-arn",$albArn,"--region",$Region) } catch { }
if (-not $listeners -or $listeners.Listeners.Count -eq 0) {
  [void](Invoke-AwsJson @("elbv2","create-listener","--load-balancer-arn",$albArn,"--protocol","HTTP","--port","80","--default-actions",("Type=forward,TargetGroupArn=$tgArn"),"--region",$Region))
} else {
  $existingListener = $listeners.Listeners | Where-Object { $_.Port -eq 80 } | Select-Object -First 1
  if ($existingListener) {
    [void](Invoke-AwsJson @("elbv2","modify-listener","--listener-arn",$existingListener.ListenerArn,"--default-actions",("Type=forward,TargetGroupArn=$tgArn"),"--region",$Region))
  }
}

try { [void](Invoke-AwsJson @("logs","create-log-group","--log-group-name","/ecs/ecsx-music-api","--region",$Region)) } catch { }

$clusterLookup = Invoke-AwsJson @("ecs","describe-clusters","--clusters",$ClusterName,"--region",$Region)
if (-not $clusterLookup -or $clusterLookup.clusters.Count -eq 0) {
  [void](Invoke-AwsJson @("ecs","create-cluster","--cluster-name",$ClusterName,"--region",$Region))
}

$taskTemplate = Get-Content -Raw -Path $TaskTemplatePath
$frontendConfigUrl = "$FrontendUrl/login.html"
$taskTemplate = $taskTemplate.Replace("<ACCOUNT_ID>", $AccountId)
$taskTemplate = $taskTemplate.Replace("<REGION>", $Region)
$taskTemplate = $taskTemplate.Replace("<account>", $AccountId)
$taskTemplate = $taskTemplate.Replace("<region>", $Region)
$taskTemplate = $taskTemplate.Replace("http://ecsx-frontend-<account>-<region>.s3-website-<region>.amazonaws.com", $FrontendUrl)
$taskTemplate = $taskTemplate.Replace("http://ecsx-frontend-<account>-<region>.s3-website-<region>.amazonaws.com/login.html", $frontendConfigUrl)
$taskTemplate = $taskTemplate.Replace("<IMAGE_URI>", $ImageUri)
Set-Content -Path $TempTaskDefinition -Value $taskTemplate -Encoding utf8

$taskDef = Invoke-AwsJson @("ecs","register-task-definition","--cli-input-json","file://$TempTaskDefinition","--region",$Region)
$taskDefArn = $taskDef.taskDefinition.taskDefinitionArn

if (-not $SkipFrontend) {
  Update-FrontendConfig -ApiBaseUrl "http://$albDns" -FrontendTitle "MusicCloud"

  try {
    if ($Region -eq "us-east-1") {
      [void](Invoke-AwsJson @("s3api","create-bucket","--bucket",$FrontendBucket,"--region",$Region))
    } else {
      [void](Invoke-AwsJson @("s3api","create-bucket","--bucket",$FrontendBucket,"--region",$Region,"--create-bucket-configuration",("LocationConstraint=$Region")))
    }
  } catch { }

  try { [void](Invoke-AwsJson @("s3api","put-public-access-block","--bucket",$FrontendBucket,"--public-access-block-configuration","BlockPublicAcls=false,IgnorePublicAcls=false,BlockPublicPolicy=false,RestrictPublicBuckets=false","--region",$Region)) } catch { }
  try { [void](Invoke-AwsJson @("s3api","put-bucket-website","--bucket",$FrontendBucket,"--website-configuration",'{"IndexDocument":{"Suffix":"login.html"},"ErrorDocument":{"Key":"login.html"}}',"--region",$Region)) } catch { }

  $policy = @"
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "PublicReadForStaticWebsite",
      "Effect": "Allow",
      "Principal": "*",
      "Action": "s3:GetObject",
      "Resource": "arn:aws:s3:::$FrontendBucket/*"
    }
  ]
}
"@
  $policyPath = Join-Path $env:TEMP "ecsx-frontend-policy.json"
  Set-Content -Path $policyPath -Value $policy -Encoding utf8
  try { [void](Invoke-AwsJson @("s3api","put-bucket-policy","--bucket",$FrontendBucket,"--policy","file://$policyPath","--region",$Region)) } catch { }

  [void](Invoke-Aws @("s3","sync",$FrontendPath,"s3://$FrontendBucket","--delete","--region",$Region))
}

$serviceExists = $false
try {
  $serviceLookup = Invoke-AwsJson @("ecs","describe-services","--cluster",$ClusterName,"--services",$ServiceName,"--region",$Region)
  $serviceExists = $serviceLookup.services.Count -gt 0 -and $serviceLookup.services[0].status -ne "INACTIVE" -and $serviceLookup.services[0].status -ne "MISSING"
} catch { }

$subnetsValue = "[" + ($PublicSubnetIds -join ",") + "]"
$networkConfig = "awsvpcConfiguration={subnets=$subnetsValue,securityGroups=[$taskSg],assignPublicIp=ENABLED}"
$loadBalancerConfig = "targetGroupArn=$tgArn,containerName=ecsx-music-api,containerPort=80"

if ($serviceExists) {
  [void](Invoke-AwsJson @("ecs","update-service","--cluster",$ClusterName,"--service",$ServiceName,"--task-definition",$taskDefArn,"--desired-count","1","--force-new-deployment","--region",$Region))
} else {
  [void](Invoke-AwsJson @("ecs","create-service","--cluster",$ClusterName,"--service-name",$ServiceName,"--task-definition",$taskDefArn,"--desired-count","1","--launch-type","FARGATE","--network-configuration",$networkConfig,"--load-balancers",$loadBalancerConfig,"--region",$Region))
}

try { [void](Invoke-AwsJson @("ecs","wait","services-stable","--cluster",$ClusterName,"--services",$ServiceName,"--region",$Region)) } catch { Write-Warning "ECS service stability wait returned an error. Check ECS and CloudWatch logs if the service is still starting." }

try {
  $healthResponse = Invoke-WebRequest -Uri "http://$albDns/api/health" -TimeoutSec 30
  if ($healthResponse.StatusCode -lt 200 -or $healthResponse.StatusCode -ge 300) {
    throw "Health endpoint returned $($healthResponse.StatusCode)"
  }
  Write-Host "Health check: OK"
} catch {
  Write-Warning "API health check failed: $($_.Exception.Message)"
}

if (-not $SkipFrontend) {
  try {
    $frontendResponse = Invoke-WebRequest -Uri "$FrontendUrl/login.html" -TimeoutSec 30
    if ($frontendResponse.StatusCode -lt 200 -or $frontendResponse.StatusCode -ge 300) {
      throw "Frontend returned $($frontendResponse.StatusCode)"
    }
    Write-Host "Frontend check: OK"
  } catch {
    Write-Warning "Frontend check failed: $($_.Exception.Message)"
  }
}

Write-Host ""
Write-Host "Deployment complete."
Write-Host "Frontend URL: $FrontendUrl"
Write-Host "API URL: http://$albDns/api/health"
Write-Host "ALB DNS: $albDns"
Write-Host "Task definition: $taskDefArn"

if (-not $SkipFrontend) {
  Write-Host "Frontend bucket: s3://$FrontendBucket"
}