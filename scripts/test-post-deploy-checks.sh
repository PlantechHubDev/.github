#!/usr/bin/env bash
# Tests post-deploy-checks.sh with a fake aws (scripts/fixtures/post-deploy/bin), first for the
# bounded rollout wait (.github#50), then each check's pass and fail. Polls are 1 s here.
# Usage: bash scripts/test-post-deploy-checks.sh   (exit 0 when every case passes)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
export PATH="$HERE/fixtures/post-deploy/bin:$PATH"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
WANT_DIGEST=sha256:$(printf 'a%.0s' $(seq 64))
export AWS_LOG=$T/aws.log FAKE_STATE=$T/n WANT_DIGEST
export PDC_ROLLOUT_POLL_SECONDS=1 PDC_ROLLOUT_WAIT_SECONDS=3
unset FAKE_ROLLOUT_SEQ FAKE_DIGEST FAKE_ERRORS FAKE_ALARM
status=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1: $2"; status=1; }
run() { # run <name> <want-exit>: the script on fixed arguments, fresh state; output in $out
  local name=$1 want=$2; : > "$AWS_LOG"; rm -f "$FAKE_STATE"
  out=$(bash "$HERE/post-deploy-checks.sh" cluster-a example-svc "$WANT_DIGEST" 2026-12-03T00:00:00Z /ecs/example prod-example 2>&1); code=$?
  if [ "$code" = "$want" ]; then pass "$name"; else fail "$name" "exit $code want $want: $out"; fi
}
has()  { if [[ $out == *"$2"* ]]; then pass "$1"; else fail "$1" "lacks '$2': $out"; fi; }
calls() { local n; n=$(grep -c "^ecs describe-services" "$AWS_LOG"); if [ "$n" = "$2" ]; then pass "$1"; else fail "$1" "$n describe-services calls, want $2"; fi; }

# --- the rollout wait (.github#50)
run "completed at once passes" 0
has "completed at once: deployment PASS" "PASS deployment COMPLETED (1 of 1 tasks)"
calls "completed at once: no extra read" 1
FAKE_ROLLOUT_SEQ=IN_PROGRESS,IN_PROGRESS,COMPLETED run "in progress, then completed: passes" 0
has "in progress, then completed: says it waited" "waited 2s for the rollout (now COMPLETED)"
has "in progress, then completed: deployment PASS" "PASS deployment COMPLETED"
calls "in progress, then completed: three reads" 3
FAKE_ROLLOUT_SEQ=IN_PROGRESS,FAILED run "in progress, then failed: fails" 1
has "failed: named" "FAIL deployment: the primary deployment is FAILED, not COMPLETED"
calls "failed: stops reading once FAILED" 2
FAKE_ROLLOUT_SEQ=IN_PROGRESS run "never completes: fails after the bound" 1
has "never completes: names the wait" "not COMPLETED after waiting 3s"
calls "never completes: bounded reads (1 + 3)" 4
PDC_ROLLOUT_POLL_SECONDS=0 run "a zero poll interval is a usage error" 64

# --- the other checks
FAKE_DIGEST=sha256:$(printf 'b%.0s' $(seq 64)) run "wrong digest fails" 1
has "wrong digest: named" "FAIL digest"
C=sha256:$(printf 'c%.0s' $(seq 64))
FAKE_DIGEST=$C FAKE_CHILD=$C run "a child manifest of the index passes" 0
has "child manifest: digest PASS" "PASS digest"
FAKE_ERRORS=2 run "ERROR lines fail" 1
has "ERROR lines: counted" "FAIL logs: 2 ERROR line(s)"
FAKE_ALARM=prod-example-error-alarm run "an alarm in ALARM fails" 1
has "alarm: named" "FAIL alarms: in ALARM: prod-example-error-alarm"
exit $status
