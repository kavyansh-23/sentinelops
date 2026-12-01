# SentinelOps

A containerised service on AWS, built entirely as code, with CI/CD, observability and SLOs. An AI on-call agent that investigates alarms is the next phase and is in progress.

**Stack:** Terraform, Amazon ECS Fargate, Application Load Balancer, ECR, CloudWatch, SNS, GitHub Actions, Docker, Checkov, Trivy.

## Project status

| Phase | Scope | Status |
|---|---|---|
| 1 | Terraform remote state (S3), 3-tier multi-AZ VPC module | Done |
| 2 | Flask app, ECR, ALB and ECS Fargate modules | Done |
| 3 | CI/CD: IaC checks, image scan, approval-gated deploy with smoke test | Done |
| 4 | Alarms, dashboard, SNS alerts, SLOs | Done |
| 5 | AI SRE agent (tool-calling loop, audit log, guarded actions) | In progress |
| 6 | Chaos scripts and MTTR measurements | Planned |

## Architecture

```mermaid
flowchart LR
  push["Git push"] --> gha["GitHub Actions"]
  gha --> checks["fmt, validate, Checkov"]
  gha --> scan["Docker build, Trivy scan"]
  gha -->|"manual approval"| ecr[("ECR")]
  ecr --> ecs
  users["Users"] --> alb["ALB"]
  subgraph vpc ["VPC, 2 Availability Zones"]
    subgraph pub ["Public subnets"]
      alb
      nat["NAT gateway"]
    end
    subgraph priv ["Private subnets"]
      ecs["ECS Fargate service"]
    end
    subgraph dbt ["Database subnets, no internet route"]
      rds[("RDS, planned")]
    end
  end
  alb --> ecs
  ecs --> logs["CloudWatch Logs"]
  alb --> metrics["CloudWatch metrics"]
  metrics --> alarms["Alarms"]
  alarms --> sns["SNS topic"]
  sns --> email["Email alerts"]
  sns -.-> agent["AI SRE agent, Phase 5"]
```

## What is built

**Infrastructure (Terraform)**
- Remote state in S3 with versioning, encryption, public access blocked and native state locking.
- VPC module: public, private and isolated database subnets across two AZs, one NAT gateway for the dev environment, and free S3 and DynamoDB gateway endpoints.
- ALB module: security group, listener, target group with health checks.
- ECS service module: Fargate task, task and execution roles, log group, security group that only accepts traffic from the ALB, and a deployment circuit breaker with automatic rollback.
- Observability module: SNS topic, a log metric filter, five CloudWatch alarms and a dashboard.
- Everything is tagged through provider-level default tags.

**CI/CD (GitHub Actions)**
- On every push and pull request: `terraform fmt -check`, `terraform validate`, Checkov IaC scan, Docker build and Trivy image scan.
- On `main`: a deploy job that waits for manual approval in a protected GitHub environment, pushes the image to ECR, registers a new ECS task definition, waits for the service to stabilise and smoke-tests the live URL against the new version.
- If the environment is not running, the deploy job pushes the image and skips the ECS steps.

**Application**
- Small Flask service with structured JSON logs and endpoints for deliberate failures (`/error`, `/slow`, `/cpu`) used for alarm and chaos testing.

## Evidence

### CI/CD pipeline
![CI/CD run](docs/screenshots/01-cicd-pipeline.png)

Terraform checks, image build and scan, then the approval-gated deploy job.

### The deployed version matches the pipeline commit
![App live](docs/screenshots/02-app-live-version.png)

The service reports version `74f62ed`, the commit SHA of the pipeline run above.

### ECS service on Fargate
![ECS service](docs/screenshots/03-ecs-service.png)

One of one task running, last deployment completed.

### Dashboard under load
![Dashboard](docs/screenshots/04-dashboard.png)

Request count and 5xx spikes, p95 latency, healthy and unhealthy targets, CPU and the count of application error logs.

### Alarm fires
![Alarm in ALARM state](docs/screenshots/05-alarm-in-alarm.png)

The 5xx-rate alarm moves to ALARM after sustained errors from the `/error` endpoint.

SNS delivers the alarm email: two of the last two datapoints were above the 5% threshold.

### Teardown verified
![Teardown checks](docs/screenshots/07-teardown-verified.png)

After each working session the environment is destroyed and checked: no NAT gateways, load balancers or ECS clusters remain.

## Human-approved actions

The agent can only propose a fix. A Step Functions workflow asks a human to approve or reject it, waits up to 15 minutes, and only then runs the executor Lambda. Every step is written to a DynamoDB audit table.

### Approved: the executor runs
![Approved execution graph](docs/screenshots/08-approval-approved-graph.png)
![Approved execution steps](docs/screenshots/09-approval-approved-table.png)

The workflow waited for the human decision, then the executor ran for about a second.

### Rejected: nothing changes
![Rejected execution steps](docs/screenshots/10-approval-rejected-table.png)

A rejection is caught and routed to the NotApproved state, so no action is taken.
## Lessons learned: when the AI was wrong

The first run with a real model produced a confident wrong diagnosis. A CloudWatch alarm fired right after a deployment because the service had just started and its metrics had no data yet. The model read the empty metric lists as zero healthy hosts, rated the incident HIGH, blamed the new deployment and proposed a rollback. The human-approval gate meant nothing was changed.

![Wrong diagnosis: HIGH report](docs/screenshots/11-agent-before-high-report.png)

Two fixes followed:
- **Prompt rules:** an empty points list means no data (not zero), a completed deployment with running equal to desired and no failed tasks is healthy, and a rollback needs positive evidence of failure.
- **Code-level guardrail:** the proposal tool re-checks the service state itself and rejects any rollback proposal that has no evidence of failure, whatever the model says.

Replaying the same alarm afterwards produced a correct LOW report that cites the stable metrics and the completed deployment:

![Correct diagnosis: LOW report](docs/screenshots/12-agent-after-low-report.png)
### The agent on a real failure

Hitting the app's `/error` endpoint produced genuine 5xx errors and pushed the 5xx-rate SLI over the 5% alarm threshold:

![5xx rate alarm graph](docs/screenshots/14-alarm-5xx-graph.png)

The agent found the 30 matching ERROR log lines and named the forced errors as the cause. It also recommended a rollback, although the logs show the same version running throughout and no deployment had changed:

![Real failure: MEDIUM report](docs/screenshots/13-agent-medium-report.png)

This report was produced before the guardrail existed. The guardrail checks that a failure exists, not that a deployment caused it, so a proposal like this would still reach a human. That is a known limitation. The planned improvement is to require the first error to appear after the latest deployment before a rollback can be proposed.

The takeaway: let the model investigate, but keep its actions behind deterministic checks and a human decision.
## Chaos experiments and measured recovery

Faults were injected with `chaos/run.ps1` against the deployed service while a traffic loop sent requests. Times are seconds after injection. Raw results are in `chaos/results/`.

| Scenario | First user error | Alarm fired | Approval requested | Recovered | User-visible impact |
|---|---|---|---|---|---|
| Task kill | 27.1 s | did not fire | n/a | 41.7 s | about 15 s |
| Bad deployment (agent, auto-approved) | 45.6 s | 344.6 s | 343.6 s | 360.3 s | about 5 min 15 s |

What the runs showed:
- ECS and the ALB replaced a killed task in about 15 seconds, faster than the alarm's two-minute evaluation window, so the alarm never fired.
- For a bad deployment, about 5 minutes passed between the first user-facing error and the alarm. After the alarm, the agent investigated, requested approval, and the service recovered about 16 seconds later. Detection latency, not response time, was the largest part of the outage.
- The agent's own investigation takes about 4 seconds of Lambda time.

Limits of these measurements:
- Each scenario was run once, so these are single measurements and not averages.
- Timings are polled every few seconds, so alarm, approval and report times within about 8 seconds of each other cannot be ordered.
- The approval was automated, so the numbers exclude human decision time.
- No manual-response baseline was measured, so the experiments make no claim about whether the agent is faster than a human.
- The script did not record the rollback's audit row; recovery is attributed to the rollback because the faulty revision returned errors on every request.

The main improvement identified is faster detection, for example fewer evaluation periods on the 5xx-rate alarm, at the cost of more false alarms.
## Service level objectives

| SLI | Definition | SLO (30 days) | Error budget |
|---|---|---|---|
| Availability | Share of requests that do not return a 5xx | 99.5% | 0.5% of requests |
| Latency | Share of requests served in under 1 second (p95) | 95% | 5% of requests may be slower |

Alarms: 5xx rate above 5% for 2 minutes (evaluated only above 10 requests per minute), p95 latency above 1 second, unhealthy targets, no healthy targets, and ECS CPU above 80%. Full details are in [`docs/slo.md`](docs/slo.md).

## Engineering notes

This runs in a managed AWS project account whose organization policy limits what can be created. Those limits shaped some decisions:

- **Region:** only Sydney (`ap-southeast-2`) is allowed, so the whole project is built there.
- **GitHub authentication:** creating an IAM OIDC provider is denied by the account's policy. Deployments therefore use a least-privilege IAM user (one ECR repository and one ECS service) whose keys live in an approval-gated GitHub environment. OIDC federation is the preferred approach and is the first thing I would switch to in an account that allows it.
- **Chaos testing:** AWS Fault Injection Service is blocked, so failures are injected with my own scripts (killing tasks, load, a bad deployment).
- **AI model:** Amazon Bedrock model quotas on this account are zero, so the agent will call an external model API, with the key kept in AWS Secrets Manager. The model is a configuration value.
- **Scanners:** Checkov and Trivy currently run in report-only mode. The plan is to fix the findings and then make both block the pipeline.
- **Deployments:** ECS rolling updates with a circuit breaker. Blue/green is a future option.

## Cost control

The NAT gateway and load balancer bill hourly, so the dev environment is applied for a working session and then destroyed. The state bucket and ECR repository persist. A budget alert is set on the account.

## Repository layout

```
.
├── app/                    Flask app and Dockerfile
├── docs/                   SLOs and screenshots
├── infra/
│   ├── bootstrap/          State bucket, ECR repository and deploy user
│   ├── envs/dev/           Dev environment
│   └── modules/
│       ├── vpc/
│       ├── alb/
│       ├── ecs-service/
│       └── observability/
└── .github/workflows/      CI/CD pipeline
```

## Deploying

```bash
# one-time: state bucket and ECR (edit the bucket name in envs/dev/backend.tf to match your account)
cd infra/bootstrap
terraform init && terraform apply

# environment
cd ../envs/dev
export TF_VAR_alert_email="you@example.com"
terraform init && terraform apply

# when finished
terraform destroy
```

## Roadmap

- [ ] AI SRE agent: tool-calling loop (logs, metrics, deployments, summary), strict tool allow-list, DynamoDB audit log
- [ ] Guarded actions (rollback, scale) with human approval through Step Functions
- [ ] Chaos scripts and measured time to detect and resolve, with and without the agent
- [ ] RDS PostgreSQL in the isolated database subnets
- [ ] Enforce Checkov and Trivy findings as pipeline gates
- [ ] Architecture diagram image and a short demo video
