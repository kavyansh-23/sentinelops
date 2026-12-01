<p align="center">
  <img src="docs/assets/banner.svg" alt="SentinelOps: a self-healing AWS platform with an AI on-call agent" width="100%">
</p>

<p align="center">
  <img src="docs/assets/stats.svg" alt="72 resources in one apply, 5 Terraform modules, 5 alarms against 2 SLOs, about 4 seconds to investigate an alarm, about 15 seconds to replace a killed task" width="100%">
</p>

A small web service on AWS (ECS Fargate), defined entirely in Terraform, with an AI agent that investigates CloudWatch alarms and proposes fixes. Nothing the agent proposes happens until a person approves it.

I built this to understand how a cloud team runs a service day to day: infrastructure as code, a deployment pipeline, alerts tied to reliability targets, and what happens when something breaks. The agent was the part I trusted least, and it taught me the most.

<img src="docs/assets/divider.svg" alt="" width="100%">

## How it fits together

<p align="center">
  <img src="docs/assets/architecture.svg" alt="Architecture: delivery pipeline, serving path, alarm to agent to human approval to executor" width="100%">
</p>

The dots in the diagram are the real flows. The top two lanes run all the time: a push goes through GitHub Actions to ECR and ECS, and users reach the service through the ALB. The purple chain is an incident. An alarm wakes the agent, which reads logs, metrics and deployments, writes a report, and can ask for a rollback or a scale-up. That request sits in a Step Functions workflow until I approve or reject it.

The network has three tiers across two Availability Zones: public subnets for the ALB and NAT gateway, private subnets for the containers, and isolated subnets with no route to the internet. There's no database in the stack yet, so that last tier is empty for now.

## Infrastructure

There are five Terraform modules (`vpc`, `alb`, `ecs-service`, `observability`, `agent`) and a small bootstrap stack for the things I never want to destroy: the S3 state bucket, the ECR repository, the incident-report SNS topic and the secret that holds the model API key. State is remote, with native locking.

A full environment is 72 resources. One `terraform apply` builds it and one `terraform destroy` removes it. The ALB and NAT gateway bill by the hour, so I only keep the environment up while I'm testing, and I check afterwards that nothing is left running.

The containers sit in private subnets and only accept traffic from the ALB's security group. ECS has a deployment circuit breaker with automatic rollback, so a release whose tasks keep failing reverts itself.

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/03-ecs-service.png" alt="ECS service with one task running"><br><sub>The ECS service: one of one tasks running</sub></td>
    <td width="50%"><img src="docs/screenshots/07-teardown-verified.png" alt="Teardown check showing no NAT gateways, load balancers or clusters"><br><sub>After every session: no NAT gateways, load balancers or clusters left</sub></td>
  </tr>
</table>

## Pipeline

On every push and pull request, GitHub Actions runs `terraform fmt -check`, `terraform validate`, a Checkov scan of the Terraform, then builds the Docker image and scans it with Trivy.

On `main`, a deploy job then waits for my approval in a protected GitHub environment. Once approved, it pushes the image to ECR, registers a new task definition, waits for the service to settle and curls the live URL to check it is serving the new version. The deploy job takes under three minutes.

The service reports its own version, which is the commit SHA. In the right-hand screenshot it matches the commit of the run on the left.

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/01-cicd-pipeline.png" alt="CI/CD run"><br><sub>Checks and scan, then the approval-gated deploy</sub></td>
    <td width="50%"><img src="docs/screenshots/02-app-live-version.png" alt="The live service reporting the commit it was built from"><br><sub>The live service reporting the commit it was built from</sub></td>
  </tr>
</table>

## Alarms and SLOs

| Objective | Target (30 days) |
|---|---|
| Availability: requests that don't return a 5xx | 99.5% |
| Latency: requests served in under 1 second | 95% |

Five CloudWatch alarms watch for the things that matter: 5xx rate above 5% for two minutes (only counted above 10 requests a minute), p95 latency over one second, unhealthy targets, no healthy targets, and CPU above 80%. There's also a dashboard. The SLO details are in [`docs/slo.md`](docs/slo.md).

<p align="center">
  <img src="docs/screenshots/04-dashboard.png" alt="Dashboard during a load test" width="90%">
</p>

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/05-alarm-in-alarm.png" alt="The 5xx-rate alarm firing"><br><sub>The 5xx-rate alarm firing</sub></td>
    <td width="50%"><img src="docs/screenshots/06-alarm-email.png" alt="The alert email"><br><sub>The alert email</sub></td>
  </tr>
</table>

<img src="docs/assets/divider.svg" alt="" width="100%">

## The agent

When an alarm goes off, SNS triggers a Lambda that runs a short tool-calling loop against an LLM. The model can only use five tools:

- `query_logs` reads recent application log lines by level
- `get_metrics` reads a time series for one of six metrics
- `get_recent_deployments` reads ECS deployment history and recent service events
- `propose_action` asks for a rollback or a scale-up, and executes nothing itself
- `post_summary` emails the incident report

The tool inputs are validated: levels and metric names are enums, time windows are clamped, and unknown tools are refused. Log text is treated as untrusted data, and the prompt says so. Every alarm, tool call and result is written to a DynamoDB audit table.

`propose_action` starts a Step Functions workflow. It emails me what's being proposed and why, then waits up to 15 minutes. I answer with a small PowerShell script that uses my AWS login, so there is no public approval link. If I approve, a separate executor Lambda runs the action. It has its own narrow permissions and re-checks that the action is on the allow-list, and scaling is capped at three tasks. If I reject, or the time runs out, nothing changes.

The model is a setting. I'm using Gemini 3.5 Flash-Lite on the free tier, and the API key lives in Secrets Manager. There's also a `mock` mode that follows a scripted investigation with no model at all, which I used to test everything else first.

<table>
  <tr>
    <td width="34%"><img src="docs/screenshots/08-approval-approved-graph.png" alt="Approved execution graph"><br><sub>Approved: the executor runs</sub></td>
    <td width="33%"><img src="docs/screenshots/09-approval-approved-table.png" alt="Approved execution step timings"><br><sub>Approved: step timings</sub></td>
    <td width="33%"><img src="docs/screenshots/10-approval-rejected-table.png" alt="Rejected execution step timings"><br><sub>Rejected: caught, nothing runs</sub></td>
  </tr>
</table>

## When the agent was wrong

The first run with a real model went badly. A fresh deployment tripped the "no healthy targets" alarm, because the service had just started and CloudWatch had no data yet. This is what the agent did, straight from the audit log:

<p align="center">
  <img src="docs/assets/agent-run.svg" alt="Audit log of the first real-model run: empty metrics read as an outage, rollback proposed" width="100%">
</p>

The model read those empty metric lists as zero healthy hosts, called the incident HIGH, blamed the new deployment and proposed a rollback. That proposal went to the approval gate, which is the point of having one: a wrong answer is cheap when a person decides what runs.

I fixed it in two ways. The prompt now says an empty list means no data, not zero, and that a completed deployment with no failed tasks is healthy. More importantly, `propose_action` now checks the service itself before it accepts a rollback request. It looks for running tasks below desired, failed tasks, 5xx counts above zero or zero healthy hosts in the data, and rejects the proposal if it finds none. The model doesn't get a vote on that.

Replaying the same alarm afterwards gave a correct report.

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/11-agent-before-high-report.png" alt="The wrong HIGH report"><br><sub>Before: HIGH, rollback recommended</sub></td>
    <td width="50%"><img src="docs/screenshots/12-agent-after-low-report.png" alt="The corrected LOW report"><br><sub>After: LOW, no action required</sub></td>
  </tr>
</table>

On a genuine failure, I sent a stream of requests to the app's `/error` endpoint. The 5xx rate crossed the threshold, and the agent found the 30 matching log lines and named the cause correctly. It also recommended a rollback, even though the same version had been running the whole time.

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/14-alarm-5xx-graph.png" alt="5xx rate during the test"><br><sub>The 5xx rate during the test</sub></td>
    <td width="50%"><img src="docs/screenshots/13-agent-medium-report.png" alt="A correct cause with a weak recommendation"><br><sub>A correct cause, a weak recommendation</sub></td>
  </tr>
</table>

That report came from before the guardrail existed, and the guardrail wouldn't fully catch it. It checks that a failure exists, not that a deployment caused it, so a proposal like this would still reach me for approval. It's a known gap, and the fix is to require that errors started after the latest deployment.

<img src="docs/assets/divider.svg" alt="" width="100%">

## Chaos experiments

I wrote `chaos/run.ps1` to inject a fault while a traffic loop sends requests, then record how long each stage takes. Raw results are in `chaos/results/`.

<p align="center">
  <img src="docs/assets/timeline.svg" alt="Timeline of the bad deployment and the killed task, in seconds after injection" width="100%">
</p>

| Scenario | First user error | Alarm fired | Approval requested | Recovered | User-visible impact |
|---|---|---|---|---|---|
| Kill a task | 27.1 s | did not fire | n/a | 41.7 s | about 15 s |
| Bad deployment (agent, auto-approved) | 45.6 s | 344.6 s | 343.6 s | 360.3 s | about 5 min 15 s |

ECS replaced the killed task faster than the alarm could evaluate, so the alarm never fired. For the bad deployment, almost all of the outage was waiting for the alarm. It took about five minutes after the first error, and recovery came about 16 seconds after the alarm. The agent's own investigation takes around four seconds of Lambda time, so the slow part is detection, not response.

These are single runs, polled every few seconds, with approval automated, so they leave out the time a person would take to decide. I didn't measure a manual-response baseline, so I'm not claiming the agent is faster than a human. The audit row for the executed rollback wasn't captured, so I'm attributing recovery to the rollback because the faulty revision returned an error on every request.

## Things that bit me

<details open>
<summary>Four problems that cost me time</summary>

- The ECR lifecycle rule originally kept the last 10 images. Each pipeline run adds a few entries, and it eventually expired the image my first task definition pointed at. The service couldn't start until I pushed it again. The rule keeps 60 now.
- Approval tokens expire. Step Functions reports a timeout as a normal finish, and my first approve script printed "Approved" even when AWS had refused the token. It checks the exit code now.
- SNS email subscriptions needed re-confirming on every apply until I moved the report topic into the bootstrap stack.
- The "no healthy targets" alarm fires briefly on every fresh deploy, since missing data counts as breaching. That alarm is what set off the wrong diagnosis above.

</details>

## Constraints I worked within

<details>
<summary>The AWS account has an organization policy I can't change</summary>

<br>

- Only the Sydney region (`ap-southeast-2`) is allowed, so everything is there.
- Creating an IAM OIDC provider is denied, so the pipeline uses a least-privilege IAM user instead. It can push to one ECR repository and update one ECS service, and its keys sit in an approval-gated GitHub environment. In an account that allows it, I'd use OIDC and drop the stored keys.
- AWS Fault Injection Service is blocked, which is why the chaos scripts are my own.
- Bedrock model quotas on the account were zero, so the agent calls an external model API.

</details>

## Known limitations

<details>
<summary>What isn't done or isn't proven</summary>

<br>

- Checkov and Trivy run in report-only mode and don't block the pipeline yet.
- Deployments are rolling updates with a circuit breaker, not blue/green.
- The rollback guardrail checks for a failure but not what caused it.
- The agent can propose a rollback or a scale-up and nothing else.
- Each chaos scenario was run once.

</details>

## Running it

<details>
<summary>Setup and teardown commands</summary>

<br>

You need an AWS account, Terraform 1.10 or newer, Docker and the AWS CLI. The account ID and bucket name in `infra/envs/dev/backend.tf` are mine, so change them for yours.

```bash
# once: state bucket, ECR repository, report topic, API key secret
cd infra/bootstrap
export TF_VAR_report_email="you@example.com"
terraform init && terraform apply

# put your model API key into the secret from the AWS console, then push an image tagged v1 to ECR

# a working session
cd ../envs/dev
export TF_VAR_alert_email="you@example.com"
export TF_VAR_llm_provider="gemini"     # or "mock"
export TF_VAR_llm_model="gemini-3.5-flash-lite"
terraform init && terraform apply

# when finished
terraform destroy
```

The pipeline expects a GitHub environment named `dev` with `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` for the deploy user. Approve or reject agent proposals with `scripts/approve.ps1`.

</details>

## Layout

```
.
├── app/                     Flask service and Dockerfile
├── chaos/                   fault injection scripts and results
├── docs/                    SLOs, screenshots and the README animations
├── infra/
│   ├── bootstrap/           state bucket, ECR, report topic, secret
│   ├── envs/dev/            the environment
│   └── modules/
│       ├── vpc/
│       ├── alb/
│       ├── ecs-service/
│       ├── observability/
│       └── agent/           Lambdas, Step Functions, audit table
├── scripts/approve.ps1      approve or reject an agent proposal
└── .github/workflows/       CI/CD
```
