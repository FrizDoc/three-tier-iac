#!/usr/bin/env bash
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

INSTANCE_ID=$(aws autoscaling describe-auto-scaling-groups --region "$REGION" \
  --auto-scaling-group-names "$ASG_NAME" \
  --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'] | [0].InstanceId" \
  --output text)
[[ "$INSTANCE_ID" == i-* ]] || { echo "No InService instance in $ASG_NAME" >&2; exit 1; }
echo "Tunnelling through $INSTANCE_ID"

CA_FILE=$(mktemp)
curl -fsSL --retry 3 -o "$CA_FILE" https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem

aws ssm start-session --region "$REGION" --target "$INSTANCE_ID" \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters "{\"host\":[\"$DB_HOST\"],\"portNumber\":[\"5432\"],\"localPortNumber\":[\"$LOCAL_PORT\"]}" \
  >/dev/null &
TUNNEL_PID=$!

cleanup() {
  pkill -P "$TUNNEL_PID" 2>/dev/null || true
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

psql "host=$DB_HOST hostaddr=127.0.0.1 port=$LOCAL_PORT dbname=appdb user=postgres sslmode=verify-full sslrootcert=$CA_FILE" \
  -v ON_ERROR_STOP=1 <<'SQL'
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'node_app') THEN
    CREATE ROLE node_app WITH LOGIN;
  END IF;
END
$$;
GRANT rds_iam TO node_app;

GRANT USAGE, CREATE ON SCHEMA public TO node_app;

\echo
\echo 'node_app role:'
\du node_app
SQL

echo "Done. App instances retry every 5 s and should turn healthy within a minute."
