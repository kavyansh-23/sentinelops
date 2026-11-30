param(
  [string]$Cluster = "sentinelops-dev-app",
  [string]$Service = "sentinelops-dev-app",
  [string]$AwsProfile = "sentinel"
)
$env:AWS_PAGER = ""
$cur = aws ecs describe-services --cluster $Cluster --services $Service --query "services[0].taskDefinition" --output text --profile $AwsProfile
$family = (($cur -split "/")[-1]) -replace ":\d+$", ""
$rev = [int](($cur -split ":")[-1])
$arns = aws ecs list-task-definitions --family-prefix $family --status ACTIVE --sort DESC --query "taskDefinitionArns" --output json --profile $AwsProfile | ConvertFrom-Json
$prev = @($arns) | Where-Object { [int](($_ -split ":")[-1]) -lt $rev } | Select-Object -First 1
if (-not $prev) { Write-Host "No previous revision to roll back to."; exit 1 }
aws ecs update-service --cluster $Cluster --service $Service --task-definition $prev --profile $AwsProfile | Out-Null
Write-Host "Rolled back to $prev"
