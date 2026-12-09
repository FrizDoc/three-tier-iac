# three-tier-iac: production-grade AWS infra for the "reporter" app

## What this is
Terraform for a three-tier AWS stack that runs the `reporter` Node.js API
(https://github.com/FrizDoc/reporter). The API returns the instance's internal IP and
hostname and logs each visitor (IP, user agent) to PostgreSQL. It is a portfolio project
aimed at DevOps roles, so it must be production-grade, not demo-grade.

## Architecture
Internet -> CloudFront + WAF (HTTPS, *.cloudfront.net) -> VPC origin -> internal ALB (private subnets)
-> EC2 Auto Scaling Group (private subnets) -> RDS PostgreSQL 18 (isolated database subnets).
Public subnets hold only the NAT gateways. Owner chose NOT to use a custom domain.

- Region: ap-south-1 (Mumbai), 2 AZs (`az_count`), one NAT gateway per AZ (deliberate: owner wants HA egress)
- App auth to Postgres: **IAM database authentication only** (no app password). The app uses
  `@aws-sdk/rds-signer` and passes `password: () => signer.getAuthToken()` to the `pg` Pool,
  SSL verified against the RDS global CA bundle.
- DB user for the app: `node_app` (has `rds_iam` role). Master user `postgres`, password managed by
  RDS in Secrets Manager (`manage_master_user_password = true`). Terraform never sees a password.
- App env vars (set in systemd unit by user_data): PORT=var.app_port (3000, app runs as non-root), PGHOST, PGPORT, PGUSER=node_app, PGDATABASE=appdb,
  AWS_REGION, PGSSL_CA_PATH. DB_AUTH left unset (app defaults to IAM).

## Conventions
- `environment` variable: `dev` (cost-saving) or `prod` (full HA + protection). Use `local.is_prod`
  to switch cost-heavy settings (Multi-AZ, retention, deletion protection). Code is always prod-shaped.
- `local.name` = `${project}-${environment}` (e.g. `reporter-dev`) for resource names.
- Tags come from `default_tags` in providers.tf. Do not add Project/Environment tags per resource.
- One file per layer. Each step appends its own variables to variables.tf and outputs to outputs.tf,
  under a `# ---------- Step N: ... ----------` header.
- State: S3 backend `frizdoc-reporter-tfstate`, key `three-tier/terraform.tfstate`, `use_lockfile = true`
  (Terraform >= 1.10). The bucket is created by `bootstrap/` (local state, prevent_destroy). Never touch it.
- AWS provider `~> 5.0`, VPC module `terraform-aws-modules/vpc/aws ~> 5.0`.
- Always show `terraform plan` and let the owner confirm before any `apply` or `destroy`.
- Owner is learning: explain each step briefly (what and why), one layer at a time.

## Roadmap (build one layer at a time, apply after each)
- [x] Step 0: bootstrap state bucket, versions.tf, providers.tf, variables.tf, .gitignore
- [x] Step 1: network.tf (VPC, public/private/database tiers, isolated DB route table, NAT per AZ,
      flow logs, S3 gateway endpoint). Applied 2026-12-09.
- [x] Step 2: security.tf (ALB SG: since Step 7, only 80 from CloudFront prefix list pl-9aa247f3; EC2 SG var.app_port (3000) from ALB SG only;
      RDS SG 5432 from EC2 SG only; EC2 egress 443 anywhere + 5432 to RDS SG). Applied 2026-12-09.
- [x] Step 3: database.tf (Postgres 18 (engine_version "18", minor auto), db.t4g.small (owner's choice),
      gp3 20 GB (RDS minimum; owner wanted 8) autoscaling to 50, storage_encrypted, custom parameter group
      (rds.force_ssl=1, log_min_duration_statement=500), backups 1 day dev / 14 prod, deletion_protection +
      final snapshot when prod, multi_az when prod, IAM auth on, apply_immediately, log exports to pre-created
      log groups with retention, performance insights 7 days). PG 18 verified orderable in ap-south-1.
      Applied 2026-12-09 (PG 18.3). rds.force_ssl needs apply_method = "pending-reboot" or plan always diffs.
- [x] Step 4: iam.tf (EC2 role: rds-db:connect on
      `arn:aws:rds-db:REGION:ACCOUNT:dbuser:${aws_db_instance.app_db.resource_id}/node_app`
      via data.aws_caller_identity; AmazonSSMManagedInstanceCore; CloudWatch agent; instance profile) Applied 2026-12-09.
- [x] Step 5: compute.tf + templates/user_data.sh.tftpl (AL2023 AMI from public SSM parameter, one launch
      template per arch, ASG mixed_instances_policy "prioritized" over instance_types
      [t4g.micro, t3a.micro, t3.micro, t4g.small] mixing arm64/x86_64, IMDSv2 hop limit 1, encrypted 8 GB gp3 root, Node 24
      (`nodejs24` + `nodejs24-npm`, binaries /usr/bin/node-24, npm-24), app runs as `reporter` system user
      under sandboxed systemd unit with Restart=always, app_git_ref (branch/tag/SHA) deployed via git fetch,
      ALB + HTTP listener forward, TG health check /health, ASG min 2 / max 4, health_check_type ELB,
      grace 300, rolling instance_refresh, CPU target tracking 50%, no desired_capacity).
      Applied 2026-12-09. t4g.micro had no capacity; fleet runs on t3a.micro (fallback).
      User_data verified: boot takes ~1 min, app fails only on missing node_app until Step 6.
- [x] Step 6: scripts/db-bootstrap.sh (idempotent): SSM port-forward laptop:15432 -> app instance -> RDS,
      master password from Secrets Manager via jq (never on disk/instance), psql sslmode=verify-full,
      creates node_app (LOGIN, rds_iam) + GRANT USAGE, CREATE ON SCHEMA public. App creates tables itself
      (db/schema.sql on startup). Needs session-manager-plugin + postgresql-client locally.
      Ran 2026-12-09: both targets healthy, API verified end to end through the ALB (client IP logged correctly).
- [x] Step 7: edge.tf (owner declined a custom domain): ALB made internal in private subnets; CloudFront
      distribution with VPC origin (aws_cloudfront_vpc_origin, http-only to ALB:80, up to 15 min to deploy),
      default *.cloudfront.net cert, redirect-to-https, Managed-CachingDisabled,
      Managed-AllViewerExceptHostHeader, Managed-SecurityHeadersPolicy, PriceClass_200 (includes India),
      http2and3, IPv6. WAF web ACL (scope CLOUDFRONT, provider aws.us_east_1): per-IP rate limit
      (waf_rate_limit, 1000/5 min), AmazonIpReputationList, CommonRuleSet, KnownBadInputsRuleSet.
      Applied 2026-12-09. URL https://d21dil7q0x9wki.cloudfront.net (distribution E3F7YZ5U48Y7IT). Verified:
      301 HTTP->HTTPS, security headers, both instances serve, client IP logged correctly, old public ALB gone.
- [x] Step 8: observability.tf: SNS topic + email subscription (alarm_email in gitignored terraform.tfvars;
      must click AWS confirmation email), 10 alarms via for_each (ALB target 5xx, ALB 5xx, unhealthy hosts,
      no healthy hosts, p95 latency, RDS CPU/free storage/free memory, app memory/disk from CWAgent),
      dashboard (incl. us-east-1 CloudFront + WAF widgets, log query), app log group /reporter/<env>/app.
      user_data: app logs to /var/log/reporter/app.log (systemd append:), logrotate, CloudWatch agent
      (logs + mem/disk, aggregated per ASG). Changing user_data rolls the fleet via instance refresh.
      Applied 2026-12-09; SNS confirmed; logs and CWAgent metrics verified.
- [x] Step 9: cicd.tf: GitHub OIDC provider; roles gha-plan (ReadOnlyAccess + state lock file, trusts
      repo:FrizDoc/three-tier-iac:pull_request), gha-apply (AdministratorAccess, trusts ...:ref:refs/heads/main),
      gha-deploy (FrizDoc/reporter main: ssm:PutParameter on /reporter/<env>/app-git-ref +
      StartInstanceRefresh). Instances read the app SHA from that SSM parameter at boot (Terraform ignores
      its value, so deploys cause no drift). Workflows: .github/workflows/terraform.yml (this repo) and
      .github/workflows/deploy.yml in FrizDoc/reporter (lives there now). GitHub settings: vars AWS_PLAN_ROLE_ARN,
      AWS_APPLY_ROLE_ARN, secret ALARM_EMAIL; reporter vars AWS_DEPLOY_ROLE_ARN, APP_REF_PARAM, ASG_NAME,
      APP_URL. main protected (PR + passing `plan` check, enforced for admins).
      Done 2026-12-09: PR #1 plan/apply via OIDC verified; first app deploy (2445d2e) rolled both instances.

## Known pitfalls (already found - do not reintroduce)
- Amazon Linux 2 is EOL (June 2026) and cannot run Node 18+ (glibc 2.26). Use AL2023:
  `dnf install -y nodejs24 nodejs24-npm git` (no NodeSource script). Node 20 is EOL (April 2026).
- user_data must download the RDS CA bundle AFTER `git clone`, or to a path outside /opt/app
  (e.g. /etc/pki/rds/global-bundle.pem). The old script did `rm -rf /opt/app` and deleted it.
- PG 15+ revokes CREATE on schema public; node_app needs the explicit GRANT or `CREATE TABLE` fails.
- Shell variables inside Terraform heredocs must be written `$${VAR}`. Nested heredocs in user_data use
  distinct terminators (LOGROTATE, CWAGENT), never a second EOF.
- ASG default health_check_type is EC2; set "ELB" so broken apps get replaced.
- Health check on / writes a DB row every 30 s; use /health.
- CloudFront must use the CachingDisabled policy (the API must not be cached). ALB SG allows only the
  CloudFront origin-facing prefix list, which weighs 55 of the SG's 60-rule limit: add no other ALB inbound rules.
- Behind CloudFront + ALB there are 2 proxies: the app should use `app.set('trust proxy', 2)`
  (currently `true`, which lets clients spoof X-Forwarded-For).
- CloudFront WAF web ACLs must be created in us-east-1 (provider = aws.us_east_1).
- t4g.micro ran out of capacity in both ap-south-1a and 1b (2026-12-09). Never pin the ASG to a single
  instance type: keep several types (both archs) in instance_types.
- GitHub OIDC uses immutable subjects here: sub = repo:FrizDoc@49214167/<repo>@<repo_id>:..., not
  repo:FrizDoc/<repo>:... (name-only trust policies get AccessDenied). IDs are variables in variables.tf.
- No SSH: there is no key pair or bastion. Use Session Manager (`aws ssm start-session`).
- Cost: 2 NAT gateways (~$65/month) plus public IPv4 charges. Run `terraform destroy` when idle.