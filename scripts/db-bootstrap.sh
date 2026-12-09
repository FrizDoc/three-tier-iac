#!/usr/bin/env bash
# ---------- Step 6: one-time database bootstrap ----------
# Creates the node_app login (IAM auth only, no password) and lets it create tables.
# The app then creates its own tables from db/schema.sql on startup.
#
# How it reaches the database (which only accepts connections from the app security group):
#   laptop:15432 --Session Manager tunnel--> an app instance --> RDS:5432
# The master password is read from Secrets Manager on this machine, held only in this
# process's environment, and never written to disk, the instance, or the terminal.
#
# Safe to re-run: every statement is idempotent.
# Needs: terraform, aws CLI, session-manager-plugin, psql, jq, curl.
set -euo pipefail

cd "$(dirname "$0")/.."

REGION="${AWS_REGION:-ap-south-1}"
LOCAL_PORT="${LOCAL_PORT:-15432}"

for tool in terraform aws session-manager-plugin psql jq curl; do
  command -v "$tool" >/dev/null || { echo "Missing tool: $tool" >&2; exit 1; }
done

echo "Reading Terraform outputs..."
ASG_NAME=$(terraform output -raw asg_name)
DB_HOST=$(terraform output -raw db_address)
SECRET_ARN=$(terraform output -raw db_master_secret_arn)

# Any healthy, running app instance works as the tunnel's far end
INSTANCE_ID=$(aws autoscaling describe-auto-scaling-groups --region "$REGION" \
  --auto-scaling-group-names "$ASG_NAME" \
  --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'] | [0].InstanceId" \
  --output text)
[[ "$INSTANCE_ID" == i-* ]] || { echo "No InService instance in $ASG_NAME" >&2; exit 1; }
echo "Tunnelling through $INSTANCE_ID"

# RDS CA bundle, so psql verifies it is really talking to RDS (sslmode=verify-full)
CA_FILE=$(mktemp)
curl -fsSL --retry 3 -o "$CA_FILE" https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem

aws ssm start-session --region "$REGION" --target "$INSTANCE_ID" \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters "{\"host\":[\"$DB_HOST\"],\"portNumber\":[\"5432\"],\"localPortNumber\":[\"$LOCAL_PORT\"]}" \
  >/dev/null &
TUNNEL_PID=$!

cleanup() {
  pkill -P "$TUNNEL_PID" 2>/dev/null || true # session-manager-plugin child
  kill "$TUNNEL_PID" 2>/dev/null || true
  rm -f "$CA_FILE"
}
trap cleanup EXIT

echo -n "Waiting for tunnel on localhost:$LOCAL_PORT"
for _ in $(seq 1 30); do
  if (echo >"/dev/tcp/127.0.0.1/$LOCAL_PORT") 2>/dev/null; then break; fi
  kill -0 "$TUNNEL_PID" 2>/dev/null || { echo; echo "Tunnel failed to start" >&2; exit 1; }
  echo -n "."
  sleep 1
done
echo

PGPASSWORD=$(aws secretsmanager get-secret-value --region "$REGION" --secret-id "$SECRET_ARN" \
  --query SecretString --output text | jq -r .password)
export PGPASSWORD

# host = name checked against the TLS certificate; hostaddr = where to actually connect (the tunnel)
psql "host=$DB_HOST hostaddr=127.0.0.1 port=$LOCAL_PORT dbname=appdb user=postgres sslmode=verify-full sslrootcert=$CA_FILE" \
  -v ON_ERROR_STOP=1 <<'SQL'
-- App login: no password, it authenticates with IAM tokens (rds_iam role)
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'node_app') THEN
    CREATE ROLE node_app WITH LOGIN;
  END IF;
END
$$;
GRANT rds_iam TO node_app;

-- PostgreSQL 15+ no longer lets every user create objects in schema public
GRANT USAGE, CREATE ON SCHEMA public TO node_app;

\echo
\echo 'node_app role:'
\du node_app
SQL

echo "Done. App instances retry every 5 s and should turn healthy within a minute."
