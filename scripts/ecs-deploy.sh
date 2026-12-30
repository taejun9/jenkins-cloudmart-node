#!/bin/bash
set -Eeuo pipefail
export AWS_PAGER=""

REGION=ap-northeast-2
CLUSTER=cloudmart-cluster
SERVICE=cloudmart-service
REPOSITORY=cloudmart-node

log() { printf '%s\n' "$*" >&2; }
fail() { log "[ERROR] $*"; exit 1; }
trap 'rc=$?; log "[ERROR] ecs-deploy.sh line ${LINENO} (exit ${rc})"' ERR

# Disabled by default for local execution. Set CLOUDMART_AWS_ENABLED=true to run AWS ECS deployment.
[[ "${CLOUDMART_AWS_ENABLED:-false}" == "true" ]] \
    || fail "AWS ECS deployment is disabled for local mode. Set CLOUDMART_AWS_ENABLED=true to run."

show_events() {
    aws ecs describe-services \
        --cluster "$CLUSTER" --services "$SERVICE" --region "$REGION" \
        --query 'services[0].events[0:10].[createdAt,message]' \
        --output table >&2 || true
}

log "[1] Read web ECR image reference"
[[ -s ecr-digest-ref.txt ]] || fail "Missing ecr-digest-ref.txt"
IMAGE="$(cat ecr-digest-ref.txt)"
log "IMAGE=$IMAGE"

log "[2] Check AWS account"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text --region "$REGION")"
[[ "$ACCOUNT" =~ ^[0-9]{12}$ ]] || fail "Invalid AWS account: $ACCOUNT"

log "[3] Validate web ECR image"
EXPECTED_PREFIX="${ACCOUNT}.dkr.ecr.${REGION}.amazonaws.com/${REPOSITORY}@sha256:"
[[ "$IMAGE" == "$EXPECTED_PREFIX"* ]] \
    || fail "Invalid ECR image: $IMAGE (expected prefix: $EXPECTED_PREFIX)"
DIGEST="${IMAGE#"$EXPECTED_PREFIX"}"
[[ "$DIGEST" =~ ^[a-f0-9]{64}$ ]] || fail "Invalid SHA256 digest: $DIGEST"

log "[4] Generate web Task Definition JSON"
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT
sed -e "s|__IMAGE__|$IMAGE|g" -e "s|__ACCOUNT_ID__|$ACCOUNT|g" \
    infra/ecs/taskdef-template.json > "$TMP"

log "[5] Register web Task Definition"
ARN="$(aws ecs register-task-definition --cli-input-json "file://$TMP" --region "$REGION" --query taskDefinition.taskDefinitionArn --output text)"
[[ "$ARN" == "arn:aws:ecs:${REGION}:${ACCOUNT}:task-definition/cloudmart-node:"* ]] \
    || fail "Unexpected Task Definition ARN: $ARN"
REVISION="${ARN##*:}"
[[ "$REVISION" =~ ^[0-9]+$ ]] || fail "Invalid Task Definition revision: $REVISION"
log "TASK_DEFINITION_ARN=$ARN"

log "[6] Update web ECS Service"
aws ecs update-service --cluster "$CLUSTER" --service "$SERVICE" \
    --task-definition "$ARN" --desired-count 1 --region "$REGION" --output json > /dev/null

log "[7] Wait for ECS Service stabilization"
if ! aws ecs wait services-stable --cluster "$CLUSTER" --services "$SERVICE" --region "$REGION"; then
    show_events
    fail "Web ECS Service did not become stable"
fi
log "ECS Service stable waiter PASSED"

log "[8] Verify Task Definition and deployment state"
COMPLETED=false
for ((i=1; i<=24; i++)); do
    RESULT="$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --region "$REGION" --output json)"
    FIELDS="$(python3 -c '
import json, sys
response = json.load(sys.stdin)
services = response.get("services", [])
if len(services) != 1 or response.get("failures"):
    sys.exit("Expected exactly one ECS service and no failures")
s = services[0]
deployments = s.get("deployments", [])
p = next((d for d in deployments if d.get("status") == "PRIMARY"), {})
values = (s.get("status"), s.get("taskDefinition"), p.get("taskDefinition"), p.get("rolloutState"), s.get("runningCount"), s.get("desiredCount"), s.get("pendingCount"), len(deployments))
print("\t".join(str(v) if v is not None else "None" for v in values))
' <<< "$RESULT")"
    IFS=$'\t' read -r STATUS ACTIVE PRIMARY STATE RUNNING DESIRED PENDING DEPLOYMENTS <<< "$FIELDS"
    log "Attempt $i/24: STATUS=$STATUS ACTIVE=$ACTIVE PRIMARY=$PRIMARY STATE=$STATE RUNNING=$RUNNING DESIRED=$DESIRED PENDING=$PENDING DEPLOYMENTS=$DEPLOYMENTS"
    if [[ "$PRIMARY" == "$ARN" && "$STATE" == FAILED ]]; then
        show_events
        fail "Web ECS rollout FAILED: $ARN"
    fi
    if [[ "$STATUS" == ACTIVE && "$ACTIVE" == "$ARN" && "$PRIMARY" == "$ARN" && "$STATE" == COMPLETED \
        && "$RUNNING" == 1 && "$DESIRED" == 1 && "$PENDING" == 0 && "$DEPLOYMENTS" == 1 ]]; then
        COMPLETED=true
        break
    fi
    if (( i < 24 )); then sleep 5; fi
done

if [[ "$COMPLETED" != true ]]; then
    show_events
    fail "Web ECS deployment verification failed (expected $ARN, active $ACTIVE, state $STATE)"
fi

log "[9] Save deployment artifacts"
printf '%s\n' "$ARN" > ecs-taskdef-arn.txt
printf '%s\n' "$IMAGE" > ecs-image.txt
log "Web ECS Deployment SUCCESS: $ARN"
log "IMAGE=$IMAGE"
log "STATE=$STATE"
