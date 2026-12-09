# three-tier-iac

Terraform for running [reporter](https://github.com/FrizDoc/reporter) on AWS. Reporter is a small Node.js API: it tells you which server answered your request and logs each visit to PostgreSQL. The app is deliberately simple. This repo is the part I care about: the infrastructure around it, built the way I'd want it in production.

![Architecture](infra-diagram.png)

Only CloudFront is reachable from the internet. The load balancer, the app servers and the database all sit in private subnets with no public IP, and each tier accepts traffic only from the tier in front of it.

## How a request gets through

1. The browser talks HTTPS to **CloudFront**. AWS WAF checks the request at the edge (rate limit per IP, AWS IP reputation list, core rule set, known bad inputs).
2. CloudFront reaches an **internal ALB** through a VPC origin, so the ALB never needs a public address. The ALB's security group only allows CloudFront's managed prefix list.
3. The ALB forwards to one of the **EC2 instances** in an Auto Scaling group spread over two AZs (port 3000, health check on `/health`).
4. The app connects to **RDS PostgreSQL 18** in isolated database subnets that have no route to the internet at all. It logs in with an IAM auth token over verified TLS, so there is no database password anywhere in the app.

## What's in the repo

| File | What it builds |
|---|---|
| `network.tf` | VPC in ap-south-1, public / private / database subnets across 2 AZs, a NAT gateway per AZ, flow logs, S3 gateway endpoint |
| `security.tf` | Security groups: CloudFront → ALB → app → database, nothing else |
| `database.tf` | RDS PostgreSQL 18, encrypted gp3 with storage autoscaling, IAM auth, master password managed by RDS in Secrets Manager, forced SSL |
| `iam.tf` | Instance role: `rds-db:connect` as `node_app` only, Session Manager, CloudWatch agent |
| `compute.tf` | Launch templates (Amazon Linux 2023, IMDSv2), ALB, target group, Auto Scaling group with rolling instance refresh and CPU target tracking |
| `edge.tf` | CloudFront with a VPC origin, caching disabled, security headers, WAF |
| `observability.tf` | SNS email alerts, 10 CloudWatch alarms, a dashboard, app log group |
| `cicd.tf` | GitHub OIDC provider and the roles GitHub Actions uses |
| `templates/user_data.sh.tftpl` | Boot script: installs Node 24, checks out the app at the deployed commit, runs it under a sandboxed systemd unit, starts the CloudWatch agent |
| `scripts/db-bootstrap.sh` | One-time database setup through a Session Manager tunnel |
| `bootstrap/` | The S3 bucket that holds Terraform state (applied once, with local state) |

## Decisions worth explaining

**No SSH, no bastion.** There is no key pair. I get a shell through Session Manager, and the one-off database setup runs through a Session Manager port-forward from my laptop.

**No passwords in Terraform.** RDS generates and stores the master password in Secrets Manager itself, so it never shows up in code, plans or state. The app doesn't have a password either: it uses IAM database authentication.

**Several instance types, not one.** The first time I applied the Auto Scaling group, AWS had no `t4g.micro` capacity in either AZ and every launch failed. The group now uses a prioritized list (`t4g.micro`, `t3a.micro`, `t3.micro`, `t4g.small`), mixing Graviton and x86 with one launch template per architecture. It falls back to the next type on its own, and it did exactly that on the next launch.

**A NAT gateway per AZ.** It's the most expensive part of the stack, but with a single NAT, losing that AZ would also cut the other AZ off from package updates and AWS APIs.

**Deploys don't touch Terraform state.** The commit to run lives in an SSM parameter. Terraform creates it but ignores its value. The reporter repo's workflow writes the new SHA there and starts an instance refresh, and new instances check out that SHA at boot. App deploys never show up as drift in `terraform plan`.

**dev and prod from the same code.** `environment = "prod"` turns on Multi-AZ RDS, 14-day backups, deletion protection on the database and the ALB, a final snapshot on destroy, and 90-day log retention. Everything else is identical.

## CI/CD

There are no AWS keys stored in GitHub. Both repos get short-lived credentials through GitHub's OIDC provider, and each IAM role trusts exactly one repo and one trigger:

| Trigger | Role | Can do |
|---|---|---|
| Pull request in this repo | `gha-plan` | Read-only. Runs `fmt`, `validate` and `plan`, and posts the plan as a PR comment |
| Push to `main` in this repo | `gha-apply` | Applies the plan |
| Push to `main` in [reporter](https://github.com/FrizDoc/reporter) | `gha-deploy` | Sets the app SHA in SSM and starts an instance refresh. Nothing else |

`main` is protected: changes go through a pull request, and the `plan` check has to pass.

One thing that caught me out: GitHub now issues OIDC tokens with an *immutable* subject that includes numeric IDs, e.g. `repo:FrizDoc@49214167/three-tier-iac@1490020693:ref:refs/heads/main`, not the `repo:FrizDoc/three-tier-iac:...` form most guides show. The trust policies use the ID form, which also means a deleted and recreated repo with the same name can't assume these roles.

## Running it yourself

You need Terraform 1.10 or later (for S3-native state locking), the AWS CLI with the Session Manager plugin, and `psql`.

```bash
# 1. State bucket (once). Change the bucket name in bootstrap/main.tf and versions.tf first.
cd bootstrap && terraform init && terraform apply && cd ..

# 2. The only required variable
echo 'alarm_email = "you@example.com"' > terraform.tfvars

# 3. Everything else
terraform init
terraform plan -out=tfplan
terraform apply tfplan

# 4. Create the app's database user (needs one running instance)
./scripts/db-bootstrap.sh
```

Confirm the SNS subscription email, or the alarms have nowhere to go. A full build takes about 25 minutes: RDS and the CloudFront VPC origin are the slow parts. `terraform output app_url` prints the CloudFront address.

For CI, set the repo variables `AWS_PLAN_ROLE_ARN` and `AWS_APPLY_ROLE_ARN` and the secret `ALARM_EMAIL`. The role ARNs come from `terraform output`. If you fork this, change `github_owner`, the repo names and their numeric IDs in `variables.tf`.

## Cost

Running in dev it's roughly $130 a month. Most of that is the two NAT gateways (~$72); the rest is RDS (`db.t4g.small`), the ALB, two micro instances, WAF and a little CloudWatch. I tear it down when I'm not using it:

```bash
terraform destroy
```

In dev the database has no deletion protection and skips the final snapshot, so this removes everything except the state bucket.

## What I'd do next

- A custom domain with an ACM certificate, so CloudFront can enforce TLS 1.2+ (the default `*.cloudfront.net` certificate can't).
- Schema migrations as a CI step before the rollout. Right now the app creates its tables on startup, which works until the first `ALTER TABLE`.
- Security scanning (tflint, checkov) on pull requests, and pinning the GitHub Actions to commit SHAs.
- A separate state and pipeline for prod, instead of switching one variable.
