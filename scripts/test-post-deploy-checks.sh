#!/usr/bin/env bash
# Tests the bounded rollout wait of post-deploy-checks.sh (.github#50) with a fake aws that answers
# rollout states in turn (scripts/fixtures/post-deploy/bin), plus a few check failures. The script's
# other cases are in test-ecs-deploy.sh (its pdc section). Polls are 1 s here.
# Usage: bash scripts/test-post-deploy-checks.sh   (exit 0 when every case passes)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
export PATH="$HERE/fixtures/post-deploy/bin:$PATH"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
WANT_DIGEST=sha256:$(printf 'a%.0s' $(seq 64))
export AWS_LOG=$T/aws.log FAKE_STATE=$T/n WANT_DIGEST
export PDC_ROLLOUT_POLL_SECONDS=1 PDC_ROLLOUT_WAIT_SECONDS=3
unset FAKE_ROLLOUT_SEQ FAKE_DIGEST FAKE_ERRORS FAKE_ALARM FAKE_DESIRED FAKE_RUNNING_COUNT FAKE_NO_TASKS FAKE_STOPPED
status=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1: $2"; status=1; }
run() { # run <name> <want-exit> [<alarm-prefix-2>]: the script on fixed arguments, fresh state; output in $out
  local name=$1 want=$2; : > "$AWS_LOG"; rm -f "$FAKE_STATE"
  out=$(bash "$HERE/post-deploy-checks.sh" cluster-a example-svc "$WANT_DIGEST" 2026-12-03T00:00:00Z /ecs/example prod-example "${@:3}" 2>&1); code=$?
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
last_ds=$(grep -n "^ecs describe-services" "$AWS_LOG" | tail -n 1 | cut -d: -f1); first_lt=$(grep -n "^ecs list-tasks" "$AWS_LOG" | head -n 1 | cut -d: -f1)
if [ -n "$last_ds" ] && [ -n "$first_lt" ] && [ "$last_ds" -lt "$first_lt" ]; then pass "in progress, then completed: tasks read after the wait"; else fail "in progress, then completed: tasks read after the wait" "describe-services line $last_ds, list-tasks line $first_lt"; fi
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
# --- the optional second alarm prefix (alarm-prefix-2, e.g. the portal's RUM alarms)
alarm_calls() { local n; n=$(grep -c "^cloudwatch describe-alarms" "$AWS_LOG"); if [ "$n" = "$2" ]; then pass "$1"; else fail "$1" "$n describe-alarms calls, want $2"; fi; }
FAKE_ALARM=prod-web-example-js-errors run "secondAlarmPrefixChecked: an alarm in ALARM under the second prefix fails" 1 prod-web-example
has "secondAlarmPrefixChecked: named" "FAIL alarms: in ALARM: prod-web-example-js-errors"
has "secondAlarmPrefixChecked: first prefix still passes" "PASS alarms (none of the 1 alarms prod-example* in ALARM)"
if grep -q -- "--alarm-name-prefix prod-web-example " "$AWS_LOG"; then pass "secondAlarmPrefixChecked: read by its prefix"; else fail "secondAlarmPrefixChecked: read by its prefix" "$(cat "$AWS_LOG")"; fi
run "secondAlarmPrefixChecked: both OK passes" 0 prod-web-example
has "secondAlarmPrefixChecked: second prefix PASS" "PASS alarms (none of the 1 alarms prod-web-example* in ALARM)"
alarm_calls "secondAlarmPrefixChecked: two alarm reads" 2
run "secondAlarmPrefixChecked: no alarm under the second prefix exits 2" 2 prod-nothing-here
has "secondAlarmPrefixChecked: says which prefix names nothing" "no alarm named prod-nothing-here*"
run "secondAlarmPrefixChecked: a space in the second prefix is a usage error" 64 "prod portal"
FAKE_ALARM=prod-web-example-js-errors run "secondAlarmPrefixUnsetUnchanged: no 7th argument ignores the portal alarm" 0
alarm_calls "secondAlarmPrefixUnsetUnchanged: one alarm read" 1
FAKE_ALARM=prod-web-example-js-errors run "secondAlarmPrefixUnsetUnchanged: an empty 7th argument is unset" 0 ""
alarm_calls "secondAlarmPrefixUnsetUnchanged: empty, one alarm read" 1
FAKE_ALARM=prod-example-error-alarm run "secondAlarmPrefixChecked: first prefix in ALARM still fails with a second prefix" 1 prod-web-example
has "secondAlarmPrefixChecked: first prefix named" "FAIL alarms: in ALARM: prod-example-error-alarm"
# --- a service scaled to zero (desired count 0, e.g. before its first release, infrastructure-live#160)
FAKE_DESIRED=0 FAKE_RUNNING_COUNT=0 FAKE_NO_TASKS=1 run "desiredZeroNoTask: passes" 0
has "desiredZeroNoTask: digest PASS, nothing to check" "PASS digest (no task to check: desired count 0)"
has "desiredZeroNoTask: deployment PASS (0 of 0)" "PASS deployment COMPLETED (0 of 0 tasks)"
has "desiredZeroNoTask: logs PASS, nothing to check" "PASS logs (no task to check: desired count 0)"
has "desiredZeroNoTask: alarms still checked" "PASS alarms"
if [[ $out == *FAIL* ]]; then fail "desiredZeroNoTask: no FAIL line" "$out"; else pass "desiredZeroNoTask: no FAIL line"; fi
FAKE_DESIRED=1 FAKE_RUNNING_COUNT=0 FAKE_NO_TASKS=1 run "desiredOneNoTask: still fails" 1
has "desiredOneNoTask: digest FAIL as before" "FAIL digest: no task of example-svc is running"
has "desiredOneNoTask: deployment FAIL as before" "FAIL deployment: 0 of 1 desired tasks running"
has "desiredOneNoTask: logs FAIL as before" "FAIL logs: no task of the primary deployment"
FAKE_DESIRED=0 FAKE_RUNNING_COUNT=0 FAKE_NO_TASKS=1 FAKE_ALARM=prod-example-error-alarm run "desiredZeroNoTask: an alarm in ALARM still fails" 1
# desired 0 and no RUNNING task, but a crashed STOPPED task of the primary deployment: its stream is still scanned.
FAKE_DESIRED=0 FAKE_RUNNING_COUNT=0 FAKE_NO_TASKS=1 FAKE_STOPPED=1 FAKE_ERRORS=1 run "desiredZeroCrashedTask: ERROR in its stream fails" 1
has "desiredZeroCrashedTask: logs FAIL" "FAIL logs: 1 ERROR line(s) in the new tasks' streams"
if grep -q -- "--log-stream-names ecs/app/t2" "$AWS_LOG"; then pass "desiredZeroCrashedTask: the stopped task's stream is read"; else fail "desiredZeroCrashedTask: the stopped task's stream is read" "$(cat "$AWS_LOG")"; fi
FAKE_DESIRED=0 FAKE_RUNNING_COUNT=0 FAKE_NO_TASKS=1 FAKE_STOPPED=1 run "desiredZeroCrashedTask: no ERROR passes" 0
has "desiredZeroCrashedTask: logs scanned, not skipped" "PASS logs (no ERROR line in 1 new task stream(s)"
exit $status
