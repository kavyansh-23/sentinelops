param(
  [Parameter(Mandatory = $true)][ValidateSet("kill-task", "bad-deploy")][string]$Scenario,
  [Parameter(Mandatory = $true)][string]$Url,
  [ValidateSet("agent", "manual")][string]$Mode = "agent",
  [switch]$AutoApprove,
  [int]$TimeoutMinutes = 15,
  [string]$AwsProfile = "sentinel",
  [string]$Cluster = "sentinelops-dev-app",
  [string]$Service = "sentinelops-dev-app",
  [string]$Table = "sentinelops-dev-agent-audit"
)

$env:AWS_PAGER = ""
$alarmName = if ($Scenario -eq "bad-deploy") { "sentinelops-dev-5xx-rate" } else { "sentinelops-dev-no-healthy-hosts" }

function Probe {
  try { return [int](Invoke-WebRequest "$Url/" -UseBasicParsing -TimeoutSec 5).StatusCode }
  catch {
    if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode }
    return 0
  }
}

function AlarmState {
  return (aws cloudwatch describe-alarms --alarm-names $alarmName --query "MetricAlarms[0].StateValue" --output text --profile $AwsProfile)
}

function AuditFirst($kind, $needle) {
  $vals = @{ ":k" = @{ S = $kind }; ":t" = @{ S = $T0iso }; ":p" = @{ S = $needle } } | ConvertTo-Json -Compress -Depth 5
  Set-Content "$PSScriptRoot\av.json" $vals -Encoding ascii
  $r = aws dynamodb scan --table-name $Table --filter-expression "kind = :k AND ts > :t AND contains(payload, :p)" --expression-attribute-values "file://$PSScriptRoot\av.json" --query "Items[].{ts:ts.S,inc:incident_id.S}" --output json --profile $AwsProfile | ConvertFrom-Json
  $r = @($r)
  if ($r.Count -gt 0 -and $r[0]) {
    $first = $r | Sort-Object ts | Select-Object -First 1
    return [pscustomobject]@{ Ts = [datetimeoffset]::Parse($first.ts); Incident = $first.inc }
  }
}

function Secs($t) { if ($t) { return [math]::Round(($t - $T0).TotalSeconds, 1) } return $null }

Write-Host "Preflight: waiting for a healthy service and an OK alarm..."
$deadline = (Get-Date).AddMinutes(6)
while ((Get-Date) -lt $deadline) {
  if ((Probe) -eq 200 -and (AlarmState) -eq "OK") { break }
  Start-Sleep -Seconds 10
}
if ((Probe) -ne 200 -or (AlarmState) -ne "OK") { Write-Host "Preflight failed: service not healthy or alarm not OK."; exit 1 }

$bad = $null
if ($Scenario -eq "bad-deploy") {
  $cur = aws ecs describe-services --cluster $Cluster --services $Service --query "services[0].taskDefinition" --output text --profile $AwsProfile
  $td = aws ecs describe-task-definition --task-definition $cur --query taskDefinition --output json --profile $AwsProfile | ConvertFrom-Json
  foreach ($f in "taskDefinitionArn", "revision", "status", "requiresAttributes", "compatibilities", "registeredAt", "registeredBy") { $td.PSObject.Properties.Remove($f) }
  $vars = @($td.containerDefinitions[0].environment) + [pscustomobject]@{ name = "FAIL_RATE"; value = "1.0" }
  $td.containerDefinitions[0].environment = $vars
  $td | ConvertTo-Json -Depth 20 | Set-Content "$PSScriptRoot\bad-td.json" -Encoding ascii
  $bad = aws ecs register-task-definition --cli-input-json "file://$PSScriptRoot\bad-td.json" --query taskDefinition.taskDefinitionArn --output text --profile $AwsProfile
  Write-Host "Prepared bad revision: $bad"
}

$job = Start-Job -ScriptBlock {
  param($u)
  while ($true) {
    try { Invoke-WebRequest "$u/" -UseBasicParsing -TimeoutSec 3 | Out-Null } catch {}
    Start-Sleep -Milliseconds 400
  }
} -ArgumentList $Url
Write-Host "Traffic started. Warming up for 60 seconds..."
Start-Sleep -Seconds 60

$T0 = [datetimeoffset]::UtcNow
$T0iso = $T0.UtcDateTime.ToString("yyyy-MM-ddTHH:mm:ss")
Write-Host "Injecting fault '$Scenario' at $($T0.ToString('HH:mm:ss')) UTC (mode: $Mode)"
if ($Scenario -eq "kill-task") {
  $task = aws ecs list-tasks --cluster $Cluster --service-name $Service --query "taskArns[0]" --output text --profile $AwsProfile
  aws ecs stop-task --cluster $Cluster --task $task --reason "chaos test" --profile $AwsProfile | Out-Null
} else {
  aws ecs update-service --cluster $Cluster --service $Service --task-definition $bad --profile $AwsProfile | Out-Null
}

$ev = [ordered]@{ first_error = $null; alarm = $null; agent_report = $null; approval_requested = $null; action_executed = $null; recovered = $null }
$approvedIncident = $null
$streak = 0
$streakStart = $null
$i = 0
$end = (Get-Date).AddMinutes($TimeoutMinutes)
while ((Get-Date) -lt $end) {
  $now = [datetimeoffset]::UtcNow
  $code = Probe
  if ($code -ne 200 -and -not $ev.first_error) { $ev.first_error = $now; Write-Host "  first error seen (HTTP $code)" }
  if ($code -eq 200 -and $ev.first_error) {
    if ($streak -eq 0) { $streakStart = $now }
    $streak++
  } else { $streak = 0 }
  if ($streak -ge 3) { $ev.recovered = $streakStart; Write-Host "  recovered"; break }
  if (-not $ev.first_error -and ($now - $T0).TotalSeconds -gt 90) { Write-Host "  no visible impact after 90 seconds"; break }
  if (-not $ev.alarm -and (AlarmState) -eq "ALARM") {
    $ev.alarm = [datetimeoffset]::UtcNow
    Write-Host "  ALARM fired: $alarmName"
    if ($Mode -eq "manual") { Write-Host "  >>> NOW run: .\chaos\manual-rollback.ps1" -ForegroundColor Yellow }
  }
  if ($i % 2 -eq 0) {
    if (-not $ev.agent_report) { $r = AuditFirst "tool_call" "post_summary"; if ($r) { $ev.agent_report = $r.Ts; Write-Host "  agent report posted" } }
    if (-not $ev.approval_requested) {
      $r = AuditFirst "approval_pending" "action"
      if ($r) {
        $ev.approval_requested = $r.Ts
        Write-Host "  approval requested for $($r.Incident)"
        if ($Mode -eq "agent") {
          if ($AutoApprove) { & "$PSScriptRoot\..\scripts\approve.ps1" -Incident $r.Incident -Decision approve; $approvedIncident = $r.Incident }
          else { Write-Host "  >>> approve with: .\scripts\approve.ps1 -Incident `"$($r.Incident)`" -Decision approve" -ForegroundColor Yellow }
        }
      }
    }
    if (-not $ev.action_executed) { $r = AuditFirst "action_executed" "action"; if ($r) { $ev.action_executed = $r.Ts; Write-Host "  rollback executed" } }
  }
  $i++
  Start-Sleep -Seconds 4
}

Stop-Job $job -ErrorAction SilentlyContinue
Remove-Job $job -Force -ErrorAction SilentlyContinue

$res = [ordered]@{
  scenario = $Scenario
  mode = $Mode
  injected_at_utc = $T0.ToString("o")
  alarm_name = $alarmName
  auto_approved = [bool]$AutoApprove
  seconds_from_injection = [ordered]@{
    first_error = Secs $ev.first_error
    alarm_fired = Secs $ev.alarm
    agent_report = Secs $ev.agent_report
    approval_requested = Secs $ev.approval_requested
    action_executed = Secs $ev.action_executed
    recovered = Secs $ev.recovered
  }
}
$out = "$PSScriptRoot\results\$Scenario-$Mode-$($T0.ToString('yyyyMMdd-HHmmss')).json"
$res | ConvertTo-Json -Depth 5 | Set-Content $out -Encoding ascii
$res | ConvertTo-Json -Depth 5
Write-Host "Saved: $out"

if ($bad -and $ev.recovered) {
  aws ecs deregister-task-definition --task-definition $bad --profile $AwsProfile | Out-Null
  Write-Host "Deregistered the bad revision."
}
if (-not $ev.recovered) { Write-Host "WARNING: no recovery detected. Run .\chaos\manual-rollback.ps1 and check the service." -ForegroundColor Red }
Remove-Item "$PSScriptRoot\av.json", "$PSScriptRoot\bad-td.json" -ErrorAction SilentlyContinue
