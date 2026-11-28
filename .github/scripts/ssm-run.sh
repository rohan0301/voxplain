#!/usr/bin/env bash
# Run a shell script on the EC2 instance through SSM and stream its result.
#
#   .github/scripts/ssm-run.sh "<script>"
#
# Exits with the remote script's exit code (and writes it to $GITHUB_OUTPUT as
# exit_code), so deploy.sh's codes — 1 build failed, 3 rolled back, 4 rollback
# failed — reach the workflow intact instead of collapsing into "Failed".
set -euo pipefail

SCRIPT=${1:?usage: ssm-run.sh "<script>"}
: "${INSTANCE_ID:?}" "${AWS_REGION:?}"
TIMEOUT_SECONDS=${SSM_TIMEOUT_SECONDS:-2400}

# AWS-RunShellScript runs commands with /bin/sh (dash on Ubuntu). Wrap the
# script in bash so `set -o pipefail`, [[ ]] and friends behave as written.
WRAPPED=$(printf 'export HOME=/root\nbash -euo pipefail <<'"'"'__VOXPLAIN_SSM__'"'"'\n%s\n__VOXPLAIN_SSM__\n' "$SCRIPT")
PARAMS=$(jq -n --arg c "$WRAPPED" --arg t "$TIMEOUT_SECONDS" \
    '{commands: [$c], executionTimeout: [$t]}')

COMMAND_ID=$(aws ssm send-command \
    --region "$AWS_REGION" \
    --instance-ids "$INSTANCE_ID" \
    --document-name AWS-RunShellScript \
    --comment "voxplain ${GITHUB_RUN_ID:-local}" \
    --parameters "$PARAMS" \
    --query Command.CommandId --output text)
echo "SSM command: $COMMAND_ID"

STATUS=Pending
deadline=$((SECONDS + TIMEOUT_SECONDS + 120))
while (( SECONDS < deadline )); do
    sleep 10
    STATUS=$(aws ssm get-command-invocation --region "$AWS_REGION" \
        --command-id "$COMMAND_ID" --instance-id "$INSTANCE_ID" \
        --query Status --output text 2>/dev/null || echo Pending)
    case $STATUS in Pending|InProgress|Delayed) continue ;; *) break ;; esac
done

RESULT=$(aws ssm get-command-invocation --region "$AWS_REGION" \
    --command-id "$COMMAND_ID" --instance-id "$INSTANCE_ID" --output json)
echo "──── remote stdout ────"; jq -r .StandardOutputContent <<<"$RESULT"
STDERR=$(jq -r .StandardErrorContent <<<"$RESULT")
[[ -n $STDERR ]] && { echo "──── remote stderr ────"; echo "$STDERR"; }

CODE=$(jq -r .ResponseCode <<<"$RESULT")
[[ $CODE =~ ^-?[0-9]+$ ]] || CODE=1
echo "status=$STATUS exit_code=$CODE"
[[ -n ${GITHUB_OUTPUT:-} ]] && echo "exit_code=$CODE" >> "$GITHUB_OUTPUT"
exit "$CODE"
