#!/usr/bin/env bash
# Tests pth-sim.sh with fakes from scripts/fixtures/pth-sim/bin: aws, gh and npm first on PATH,
# pt-ref through PT_REF, and the pth-stack library through PTH_STACK_LIB. The runner env points at
# temp dirs (PTH_PT_DIR is a local platform-tests clone, git only, no network) and placeholder
# names, so nothing touches AWS, GitHub, docker or the real pth-test stack.
# Usage: bash scripts/test-pth-sim.sh   (exit 0 when every case passes)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
BIN=$HERE/fixtures/pth-sim/bin
export PATH="$BIN:$PATH"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export AWS_LOG=$T/aws.log GH_LOG=$T/gh.log PT_LOG=$T/pt.log NPM_LOG=$T/npm.log STACK_LOG=$T/stack.log
export PT_REF=$BIN/pt-ref PTH_STACK_LIB=$BIN/pth-stack GITHUB_STEP_SUMMARY=$T/summary.md
unset FAKE_DOWN_SLEEP PTH_SIM_RUN_LIMIT_SECONDS FAKE_STACK_LEASE_AFTER_WAIT FAKE_STACK_WAIT FAKE_SSO FAKE_SSO_FROM FAKE_URI FAKE_TAGS FAKE_GH_EXIT FAKE_DEPLOYED_2 FAKE_TEST_EXIT FAKE_TEST_SLEEP FAKE_UP_EXIT FAKE_UP_MCP_EXIT FAKE_MCP_EXIT FAKE_MCP_SLEEP FAKE_TEST_TOUCH FAKE_CI_EXIT FAKE_STACK_BUSY FAKE_STACK_REFUSE PT_EXIT PT_ERR
unset PTH_STACK PTH_STACK_LOCK DEV PTH_PORTAL_IMAGE PTH_PORTAL_BUILD PTH_ECS_SERVICE PTH_PORTAL_REF
unset FAKE_ECR_FAIL FAKE_FETCH_FAIL
export PTH_SIM_RETRY_SECONDS=0 FAKE_STATE=$T/fake-state; mkdir -p "$FAKE_STATE"
unset FAKE_NO_TASKS FAKE_DESIRED FAKE_DESCRIBE_FAIL FAKE_SERVICE_MISSING FAKE_MASTER FAKE_TAG_FAIL PTH_MCP FAKE_SERVICE

# The runner env (set in the pth-test runner's environment; placeholders here). PTH_PT_DIR is a
# clone of a local platform-tests "origin"; pt-ref names its commit.
export PTH_ECS_CLUSTER=cluster-a PTH_ECS_SERVICE_TEMPLATE='svc-{short}-ecs' PTH_AWS_PROFILE=profile-a
export PTH_PT_DIR=$T/runner/platform-tests PTH_DEMO_DIR=$T/runner/demo PTH_DOCKER_HOST=unix://$T/runner/docker.sock
export NPM_ENV_LOG=$T/npm-env.log
RUNNER_ENV="PTH_ECS_CLUSTER PTH_ECS_SERVICE_TEMPLATE PTH_AWS_PROFILE PTH_STACK_LIB PT_REF PTH_PT_DIR PTH_DEMO_DIR PTH_DOCKER_HOST"
G() { git -c commit.gpgsign=false -c core.hooksPath=/dev/null -c user.name=t -c user.email=t@example.invalid "$@"; }
G init -q -b master "$T/pt-origin" && G -C "$T/pt-origin" commit -q --allow-empty -m one
PTSHA=$(git -C "$T/pt-origin" rev-parse HEAD)
mkdir -p "$T/runner" && G clone -q "$T/pt-origin" "$PTH_PT_DIR"

Q=sha256:$(printf 'a%.0s' $(seq 64))           # queue image digest
D=sha256:$(printf 'd%.0s' $(seq 64))           # digest prod runs
DEPLOYED=$(printf '1%.0s' $(seq 40))           # its commit (fake gh)
QSHA=$(printf '2%.0s' $(seq 40))               # queue commit
export FAKE_QUEUE=$Q FAKE_DEPLOYED=$D FAKE_COMMIT=$DEPLOYED PT_OUT="$PTSHA master"
SVC=example-service
# The queue entry's branch (merge_group head_ref) and the repo, as pth-sim.yml passes them.
QREF=gh-readonly-queue/master/pr-12-$QSHA
export MG_HEAD_REF=refs/heads/$QREF GITHUB_REPOSITORY=PlantechHubDev/$SVC
unset FAKE_REF_EXIT FAKE_REF_ERR
status=0

pass() { echo "PASS $1"; }
fail() { echo "FAIL $1: $2"; status=1; }
# run <name> <want-exit> <args...>: pth-sim.sh with fresh logs; stdout+stderr in $out.
run() {
  local name=$1 want=$2; shift 2
  : > "$AWS_LOG"; : > "$GH_LOG"; : > "$PT_LOG"; : > "$NPM_LOG"; : > "$NPM_ENV_LOG"; : > "$STACK_LOG"; : > "$GITHUB_STEP_SUMMARY"
  out=$(bash "$HERE/pth-sim.sh" "$@" 2>&1); code=$?
  if [ "$code" = "$want" ]; then pass "$name"; else fail "$name" "exit $code want $want; output: $out"; fi
}
has()    { if [[ $out == *"$2"* ]]; then pass "$1"; else fail "$1" "output lacks '$2': $out"; fi; }
logs()   { if grep -qF -- "$3" "$2"; then pass "$1"; else fail "$1" "$(basename "$2") lacks '$3': $(cat "$2")"; fi; }
nologs() { if grep -qF -- "$3" "$2"; then fail "$1" "$(basename "$2") has '$3'"; else pass "$1"; fi; }
empty()  { if [ -s "$2" ]; then fail "$1" "$(basename "$2") not empty: $(cat "$2")"; else pass "$1"; fi; }
last()   { local l; l=$(printf '%s\n' "$out" | tail -n 1); if [ "$l" = "$2" ]; then pass "$1"; else fail "$1" "last line '$l' want '$2'"; fi; }
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "got '$2' want '$3'"; fi; }

# --- usage (64)
run "usage: empty digest exits 64" 64 $SVC "" "$QSHA"
has "usage: empty digest says why" "digest must be sha256:"
last "usage: RESULT 64 is the last line" "RESULT 64"
run "usage: short digest exits 64" 64 $SVC "sha256:abc" "$QSHA"
run "usage: missing queue sha exits 64" 64 $SVC "$Q"
run "usage: bad queue sha exits 64" 64 $SVC "$Q" "1234567"
run "usage: bad service name exits 64" 64 "example" "$Q" "$QSHA"
empty "usage: no aws call" "$AWS_LOG"
# --- the runner env: every value is required, with no default in this public repo
for v in $RUNNER_ENV; do
  out=$(env -u "$v" bash "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" 2>&1); code=$?
  if [ "$code" = 64 ]; then pass "runner env: $v unset exits 64"; else fail "runner env: $v unset exits 64" "exit $code; output: $out"; fi
  has "runner env: $v unset is named" "$v"
done
: > "$AWS_LOG"; : > "$GH_LOG"
unset_all=()
for v in $RUNNER_ENV; do unset_all+=(-u "$v"); done
out=$(env "${unset_all[@]}" bash "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" 2>&1); code=$?
if [ "$code" = 64 ]; then pass "runner env: all unset exits 64"; else fail "runner env: all unset exits 64" "exit $code; output: $out"; fi
for v in $RUNNER_ENV; do has "runner env: all unset names $v" "$v"; done
last "runner env: RESULT 64 is the last line" "RESULT 64"
empty "runner env: no gh call" "$GH_LOG"
empty "runner env: no aws call" "$AWS_LOG"
PTH_ECS_SERVICE_TEMPLATE=prod-svc run "runner env: service template without {short} exits 64" 64 $SVC "$Q" "$QSHA"
has "runner env: says {short} is missing" "{short}"

MG_HEAD_REF="" run "usage: MG_HEAD_REF unset exits 64" 64 $SVC "$Q" "$QSHA"
has "usage: MG_HEAD_REF unset says so" "MG_HEAD_REF"
MG_HEAD_REF=refs/heads/feat/12-x run "usage: MG_HEAD_REF not a queue branch exits 64" 64 $SVC "$Q" "$QSHA"
has "usage: MG_HEAD_REF not a queue branch says so" "gh-readonly-queue"
empty "usage: MG_HEAD_REF not a queue branch, no gh call" "$GH_LOG"
MG_HEAD_REF="refs/heads/gh-readonly-queue/../../../x/pr-12-$QSHA" run "usage: MG_HEAD_REF with .. exits 64" 64 $SVC "$Q" "$QSHA"
empty "usage: MG_HEAD_REF with .., no gh call" "$GH_LOG"
MG_HEAD_REF="refs/heads/gh-readonly-queue/master/pr-12-${QSHA}?x=1" run "usage: MG_HEAD_REF with query junk exits 64" 64 $SVC "$Q" "$QSHA"
MG_HEAD_REF=refs/tags/$QREF run "usage: MG_HEAD_REF under refs/tags exits 64" 64 $SVC "$Q" "$QSHA"
# The short form (no refs/heads/) is accepted too, and looks up the same branch.
MG_HEAD_REF=$QREF run "short MG_HEAD_REF accepted" 0 $SVC "$Q" "$QSHA"
if [ "$(head -n 1 "$GH_LOG")" = "api repos/PlantechHubDev/$SVC/git/ref/heads/$QREF" ]; then pass "short MG_HEAD_REF: same branch lookup"; else fail "short MG_HEAD_REF: same branch lookup" "$(cat "$GH_LOG")"; fi
GITHUB_REPOSITORY="" run "usage: GITHUB_REPOSITORY unset exits 64" 64 $SVC "$Q" "$QSHA"

# --- the queue entry is gone (5): checked first, before SSO, pt-ref, the lock or npm
FAKE_REF_EXIT=1 FAKE_REF_ERR="gh: Not Found (HTTP 404)" run "queue entry gone exits 5" 5 $SVC "$Q" "$QSHA"
has "queue entry gone: says so" "queue entry gone"
has "queue entry gone: names the branch" "$QREF"
last "queue entry gone: RESULT 5 is the last line" "RESULT 5"
logs "queue entry gone: looked up the queue branch" "$GH_LOG" "api repos/PlantechHubDev/$SVC/git/ref/heads/$QREF"
empty "queue entry gone: no aws call (SSO not touched)" "$AWS_LOG"
empty "queue entry gone: no pt-ref call" "$PT_LOG"
empty "queue entry gone: no stack taken" "$STACK_LOG"
empty "queue entry gone: no npm call" "$NPM_LOG"
# .github#87 option B: still exit 5 (red, no gate change), and it says plainly nothing needs doing.
has "queue entry gone: a notice says there is nothing to do" "::notice::queue entry gone: nothing to do; GitHub ignores this run's result"
logs "queue entry gone: the summary says it was not a failure of the change" "$GITHUB_STEP_SUMMARY" "skipped: entry gone (not a failure of the change)"
logs "queue entry gone: summary says so" "$GITHUB_STEP_SUMMARY" "queue entry gone"
FAKE_REF_EXIT=1 FAKE_REF_ERR="gh: Bad credentials (HTTP 401)" run "queue branch lookup error exits 2" 2 $SVC "$Q" "$QSHA"
has "queue branch lookup error: passes gh's reason on" "Bad credentials"
empty "queue branch lookup error: no aws call" "$AWS_LOG"
empty "queue branch lookup error: no npm call" "$NPM_LOG"
last "queue branch lookup error: RESULT 2 is the last line" "RESULT 2"

# --- happy path
run "pass: exits 0" 0 $SVC "$Q" "$QSHA"
last "pass: RESULT 0 is the last line" "RESULT 0"
logs "pass: queue branch checked first" "$GH_LOG" "api repos/PlantechHubDev/$SVC/git/ref/heads/$QREF"
if [ "$(head -n 1 "$GH_LOG")" = "api repos/PlantechHubDev/$SVC/git/ref/heads/$QREF" ]; then pass "pass: queue branch is the first gh call"; else fail "pass: queue branch is the first gh call" "$(cat "$GH_LOG")"; fi
logs "pass: running digest read from ECS (cluster and service from the runner env)" "$AWS_LOG" "ecs list-tasks --cluster cluster-a --service-name svc-example-ecs --desired-status RUNNING"
logs "pass: describe-tasks in the runner env's cluster" "$AWS_LOG" "ecs describe-tasks --cluster cluster-a"
logs "pass: aws runs with the runner env's profile" "$AWS_LOG" "[profile profile-a]"
logs "pass: queue digest checked in the service's repo" "$AWS_LOG" "ecr describe-images --repository-name $SVC --image-ids imageDigest=$Q"
logs "pass: deployed commit from the sha- tag" "$GH_LOG" "commits/1111111"
logs "pass: pt-ref in release mode deployed..queue" "$PT_LOG" "$SVC --release $DEPLOYED..$QSHA"
logs "pass: env:up with the queue image by digest (short name)" "$NPM_LOG" "run env:up -- --portal --prod-fleet --image example=registry.example/$SVC@$Q"
logs "pass: env:up gets the runner env's docker host" "$NPM_ENV_LOG" "DOCKER_HOST=$PTH_DOCKER_HOST"
logs "pass: env:up gets the runner env's demo dir" "$NPM_ENV_LOG" "PTH_DEMO_DIR=$PTH_DEMO_DIR"
logs "pass: tests allow a non-master image" "$NPM_LOG" "test -- --allow-non-master"
logs "pass: npm runs in the verify worktree" "$NPM_LOG" "$PTH_PT_DIR/.worktrees/verify-1 | ci"
if [ "$(git -C "$PTH_PT_DIR/.worktrees/verify-1" rev-parse HEAD 2>/dev/null)" = "$PTSHA" ]; then pass "pass: worktree detached at the pt-ref commit"; else fail "pass: worktree detached at the pt-ref commit" "HEAD is not $PTSHA"; fi
logs "pass: phases recorded" "$STACK_LOG" "phase tests"
logs "pass: stack released with 0" "$STACK_LOG" "released 0"
logs "pass: summary names the platform-tests commit" "$GITHUB_STEP_SUMMARY" "$PTSHA"
logs "pass: summary names the queue commit" "$GITHUB_STEP_SUMMARY" "$QSHA"
logs "pass: summary names the deployed commit" "$GITHUB_STEP_SUMMARY" "$DEPLOYED"
logs "pass: summary names the service" "$GITHUB_STEP_SUMMARY" "$SVC"
logs "pass: summary gives the result" "$GITHUB_STEP_SUMMARY" "pass"

# --- test failure (1), cleanup ran
FAKE_TEST_EXIT=1 run "test failure exits 1" 1 $SVC "$Q" "$QSHA"
last "test failure: RESULT 1 is the last line" "RESULT 1"
logs "test failure: env:down ran" "$NPM_LOG" "run env:down"
logs "test failure: stack released with 1" "$STACK_LOG" "released 1"
logs "test failure: summary says failed" "$GITHUB_STEP_SUMMARY" "fail"
FAKE_UP_EXIT=7 run "env:up failure exits 1" 1 $SVC "$Q" "$QSHA"
nologs "env:up failure: no tests run" "$NPM_LOG" "| test"
logs "env:up failure: env:down ran" "$NPM_LOG" "run env:down"

# --- two paired changes (3)
PT_EXIT=2 PT_ERR="pt-ref: 2 paired platform-tests PRs in $DEPLOYED..$QSHA: platform-tests#11 (via $SVC#5), platform-tests#12 (via $SVC#6); split the release" \
  run "two paired PRs exit 3" 3 $SVC "$Q" "$QSHA"
has "two paired: names the first PR" "platform-tests#11"
has "two paired: names the second PR" "platform-tests#12"
last "two paired: RESULT 3 is the last line" "RESULT 3"
empty "two paired: no npm call" "$NPM_LOG"
empty "two paired: no stack taken" "$STACK_LOG"
PT_EXIT=2 PT_ERR="pt-ref: GraphQL error" run "other pt-ref error exits 2" 2 $SVC "$Q" "$QSHA"
empty "pt-ref error: no npm call (no fallback to master)" "$NPM_LOG"
last "pt-ref error: RESULT 2 is the last line" "RESULT 2"
PT_EXIT=0 PT_OUT="" run "pt-ref prints nothing: exit 2" 2 $SVC "$Q" "$QSHA"

# --- expired SSO (4): before npm and the lock
FAKE_SSO=expired run "SSO expired exits 4" 4 $SVC "$Q" "$QSHA"
has "SSO expired: plain message" "SSO session expired: run aws sso login"
last "SSO expired: RESULT 4 is the last line" "RESULT 4"
empty "SSO expired: no npm call" "$NPM_LOG"
empty "SSO expired: no stack taken" "$STACK_LOG"
empty "SSO expired: no pt-ref call" "$PT_LOG"
FAKE_SSO=missing run "SSO missing credentials exits 4" 4 $SVC "$Q" "$QSHA"
has "SSO missing: plain message" "SSO session expired: run aws sso login"
empty "SSO missing: no npm call" "$NPM_LOG"

# --- SSO expires while waiting for the stack: re-checked after the lease, exit 4, lease released
FAKE_SSO_FROM=sts run "SSO expired after the lease exits 4" 4 $SVC "$Q" "$QSHA"
logs "SSO after lease: identity re-checked" "$AWS_LOG" "sts get-caller-identity"
nologs "SSO after lease: env:up never ran" "$NPM_LOG" "env:up"
logs "SSO after lease: stack released" "$STACK_LOG" "released"
has "SSO after lease: plain message" "SSO session expired: run aws sso login"
last "SSO after lease: RESULT 4 is the last line" "RESULT 4"
FAKE_SSO_FROM=sts-missing run "no credentials after the lease exits 4" 4 $SVC "$Q" "$QSHA"

# --- wrong or stale digests (2)
FAKE_QUEUE=sha256:$(printf 'f%.0s' $(seq 64)) run "queue digest not in this service's ECR exits 2" 2 $SVC "$Q" "$QSHA"
has "queue digest unknown: names the service" "not an image in $SVC"
last "queue digest unknown: RESULT 2 is the last line" "RESULT 2"
empty "queue digest unknown: no npm call" "$NPM_LOG"
same "queue digest unknown: an image that is not there is not retried" "$(grep -c "imageDigest=$Q" "$AWS_LOG")" 1
if [[ $out == *retrying* ]]; then fail "queue digest unknown: no retry, no wait" "output has a retry line: $out"; else pass "queue digest unknown: no retry, no wait"; fi
has "queue digest unknown: keeps the AWS error text" "ImageNotFoundException"
# .github#87: one retry of the ECR digest lookup and of the platform-tests fetch.
rm -f "$FAKE_STATE"/*.count
FAKE_ECR_FAIL=1 run "ECR lookup fails once, then works: exits 0" 0 $SVC "$Q" "$QSHA"
has "ECR retry: says it retries" "retrying in 0s"
same "ECR retry: two lookups" "$(grep -c "imageDigest=$Q" "$AWS_LOG")" 2
rm -f "$FAKE_STATE"/*.count
FAKE_ECR_FAIL=2 run "ECR lookup fails twice exits 2" 2 $SVC "$Q" "$QSHA"
has "ECR fails twice: keeps the AWS error text" "ThrottlingException"
empty "ECR fails twice: no npm call" "$NPM_LOG"
FAKE_ECR_FAIL=sso run "ECR lookup with an expired SSO token exits 4, no retry" 4 $SVC "$Q" "$QSHA"
same "ECR SSO: one lookup" "$(grep -c "imageDigest=$Q" "$AWS_LOG")" 1
rm -f "$FAKE_STATE"/*.count
FAKE_FETCH_FAIL=1 run "platform-tests fetch fails once, then works: exits 0" 0 $SVC "$Q" "$QSHA"
has "fetch retry: says it retries" "retrying in 0s"
rm -f "$FAKE_STATE"/*.count
FAKE_FETCH_FAIL=2 run "platform-tests fetch fails twice exits 2 (the run did not start)" 2 $SVC "$Q" "$QSHA"
has "fetch fails twice: keeps the git error text" "Connection reset by peer"
has "fetch fails twice: says the retry failed too" "platform-tests fetch failed again"
logs "fetch fails twice: stack released" "$STACK_LOG" "released"
rm -f "$FAKE_STATE"/*.count
FAKE_DEPLOYED_2=sha256:$(printf 'e%.0s' $(seq 64)) run "prod mid-deploy (two digests) exits 2" 2 $SVC "$Q" "$QSHA"
has "mid-deploy: says so" "different digests"
FAKE_TAGS="master" run "deployed digest without sha- tag exits 2" 2 $SVC "$Q" "$QSHA"
empty "no sha- tag: no npm call" "$NPM_LOG"

# --- busy pool: says it waits, never silent
FAKE_STACK_BUSY=1 FAKE_STACK_WAIT=1 run "busy pool: gives up with exit 2 when no stack comes" 2 $SVC "$Q" "$QSHA"
has "busy pool: says it is waiting" "waiting for a pth-test stack"
nologs "busy pool: env:up never ran" "$NPM_LOG" "env:up"
FAKE_STACK_REFUSE=1 run "per-session refusal exits 2" 2 $SVC "$Q" "$QSHA"
empty "refusal: no npm call" "$NPM_LOG"
last "refusal: RESULT 2 is the last line" "RESULT 2"

# --- registry URI shape
FAKE_URI="registry.example/example-service extra" run "malformed repository URI exits 2" 2 $SVC "$Q" "$QSHA"
empty "bad URI: no npm call" "$NPM_LOG"
FAKE_URI="" run "empty repository URI exits 2" 2 $SVC "$Q" "$QSHA"

# --- setup failures after the lease (2), lease released
FAKE_CI_EXIT=1 run "npm ci failure exits 2" 2 $SVC "$Q" "$QSHA"
nologs "npm ci failure: env:up never ran" "$NPM_LOG" "env:up"
logs "npm ci failure: stack released" "$STACK_LOG" "released"
last "npm ci failure: RESULT 2 is the last line" "RESULT 2"
PT_OUT="$(printf '9%.0s' $(seq 40)) master" run "worktree checkout failure exits 2" 2 $SVC "$Q" "$QSHA"
nologs "checkout failure: npm never ran" "$NPM_LOG" "| ci"
last "checkout failure: RESULT 2 is the last line" "RESULT 2"

# --- a job cancel or timeout (SIGTERM) releases the lease through the library's traps
: > "$NPM_LOG"; : > "$STACK_LOG"; : > "$GITHUB_STEP_SUMMARY"
FAKE_TEST_SLEEP=30 bash "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" > "$T/term.out" 2>&1 & spid=$!
for _ in $(seq 100); do grep -qF '| test' "$NPM_LOG" && break; sleep 0.1; done
kill -TERM "$spid"; wait "$spid"; code=$?; out=$(cat "$T/term.out")
if [ "$code" != 0 ]; then pass "SIGTERM: exits non-zero"; else fail "SIGTERM: exits non-zero" "exit 0; output: $out"; fi
logs "SIGTERM: stack released" "$STACK_LOG" "released"
logs "SIGTERM: env:down ran" "$NPM_LOG" "run env:down"
last "SIGTERM: RESULT is the last line" "RESULT 143"
has "SIGTERM: says it was testing" "cancelled (job cancel or timeout) while testing"
# A cancel lets the teardown finish (env:down is not killed with the tests).
: > "$NPM_LOG"; : > "$STACK_LOG"
FAKE_DOWN_SLEEP=2 FAKE_TEST_SLEEP=30 bash "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" > "$T/term.out" 2>&1 & spid=$!
for _ in $(seq 100); do grep -qF '| test' "$NPM_LOG" && break; sleep 0.1; done
kill -TERM "$spid"; wait "$spid"; out=$(cat "$T/term.out")
logs "SIGTERM: a slow env:down still finishes" "$NPM_LOG" "down-finished"
logs "SIGTERM: slow teardown, stack released" "$STACK_LOG" "released"
# A cancel stops the watchdog: the limit passing during the teardown neither kills it nor reports 6.
: > "$NPM_LOG"; : > "$STACK_LOG"
PTH_SIM_RUN_LIMIT_SECONDS=3 FAKE_DOWN_SLEEP=5 FAKE_TEST_SLEEP=30 bash "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" > "$T/term.out" 2>&1 & spid=$!
for _ in $(seq 100); do grep -qF '| test' "$NPM_LOG" && break; sleep 0.1; done
kill -TERM "$spid"; wait "$spid"; out=$(cat "$T/term.out")
logs "SIGTERM near the limit: env:down still finishes" "$NPM_LOG" "down-finished"
last "SIGTERM near the limit: RESULT 143, not 6" "RESULT 143"
# A cancel or timeout during the wait for a stack says so.
: > "$NPM_LOG"; : > "$STACK_LOG"; : > "$GITHUB_STEP_SUMMARY"
FAKE_STACK_BUSY=1 FAKE_STACK_WAIT=30 bash "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" > "$T/term.out" 2>&1 & spid=$!
for _ in $(seq 100); do grep -qF 'take' "$STACK_LOG" && break; sleep 0.1; done
kill -TERM "$spid"; wait "$spid"; code=$?; out=$(cat "$T/term.out")
if [ "$code" != 0 ]; then pass "SIGTERM while waiting: exits non-zero"; else fail "SIGTERM while waiting: exits non-zero" "exit 0; output: $out"; fi
has "SIGTERM while waiting: says it was waiting" "cancelled (job cancel or timeout) while waiting for a pth-test stack"
nologs "SIGTERM while waiting: env:up never ran" "$NPM_LOG" "env:up"

# --- the run limit (.github#62): counted from the stack lease, not from job start
PTH_SIM_RUN_LIMIT_SECONDS=2 FAKE_TEST_SLEEP=30 run "run limit: a run past the limit exits 6" 6 $SVC "$Q" "$QSHA"
has "run limit: says the limit was reached while testing" "run limit reached: 0 minutes after the stack lease; stopping the run while testing"
logs "run limit: stack released" "$STACK_LOG" "released"
logs "run limit: env:down ran" "$NPM_LOG" "run env:down"
logs "run limit: summary says so" "$GITHUB_STEP_SUMMARY" "run limit reached"
last "run limit: RESULT 6 is the last line" "RESULT 6"
PTH_SIM_RUN_LIMIT_SECONDS=2 FAKE_DOWN_SLEEP=2 FAKE_TEST_SLEEP=30 run "run limit: slow teardown, exits 6" 6 $SVC "$Q" "$QSHA"
logs "run limit: a slow env:down still finishes" "$NPM_LOG" "down-finished"
logs "run limit: slow teardown, stack released" "$STACK_LOG" "released"
PTH_SIM_RUN_LIMIT_SECONDS=2 FAKE_DOWN_SLEEP=4 run "run limit: tests passed before the limit, slow teardown past it, exits 0" 0 $SVC "$Q" "$QSHA"
logs "run limit: teardown past the limit still finishes" "$NPM_LOG" "down-finished"
if [[ $out == *"run limit reached"* ]]; then fail "run limit: tests passed, no limit message" "$out"; else pass "run limit: tests passed, no limit message"; fi
PTH_SIM_RUN_LIMIT_SECONDS=2 FAKE_STACK_BUSY=1 FAKE_STACK_LEASE_AFTER_WAIT=1 FAKE_STACK_WAIT=4 run "run limit: the wait for a stack does not count" 0 $SVC "$Q" "$QSHA"
has "run limit: says it leased after waiting" "leased pth-test stack"
last "run limit: wait then pass, RESULT 0 is the last line" "RESULT 0"
run "run limit: default limit, a normal run passes" 0 $SVC "$Q" "$QSHA"
has "run limit: default is 150 minutes" "run limit 150 minutes from now"
PTH_SIM_RUN_LIMIT_SECONDS=0 run "run limit: zero is a usage error" 64 $SVC "$Q" "$QSHA"
PTH_SIM_RUN_LIMIT_SECONDS=abc run "run limit: not a number is a usage error" 64 $SVC "$Q" "$QSHA"
has "run limit: usage error names the variable" "PTH_SIM_RUN_LIMIT_SECONDS"
# --- role credentials (PTH_AWS_AUTH=env, .github#46): pth-sim.yml's OIDC step exported a read-only
# role's credentials. No SSO profile is needed or used, and platform-tests gets the same mode.
ROLE=(PTH_AWS_AUTH=env AWS_ACCESS_KEY_ID=AKIAFAKEROLE AWS_SECRET_ACCESS_KEY=fake AWS_SESSION_TOKEN=fake)
roleenv() { env -u PTH_AWS_PROFILE "${ROLE[@]}" AWS_PROFILE=stray AWS_DEFAULT_PROFILE=stray "$@"; }
: > "$AWS_LOG"; : > "$NPM_LOG"; : > "$NPM_ENV_LOG"; : > "$STACK_LOG"; : > "$GITHUB_STEP_SUMMARY"
out=$(roleenv bash "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" 2>&1); code=$?
if [ "$code" = 0 ]; then pass "role: passes without PTH_AWS_PROFILE"; else fail "role: passes without PTH_AWS_PROFILE" "exit $code; output: $out"; fi
last "role: RESULT 0 is the last line" "RESULT 0"
logs "role: aws uses the role's key" "$AWS_LOG" "[key AKIAFAKEROLE]"
nologs "role: aws never uses a profile" "$AWS_LOG" "[profile stray]"
nologs "role: aws never uses the runner profile" "$AWS_LOG" "[profile profile-a]"
logs "role: aws reads no config file from disk" "$AWS_LOG" "[config /dev/null]"
logs "role: env:up gets PTH_AWS_AUTH=env, the key and no profile" "$NPM_ENV_LOG" "PTH_AWS_AUTH=env AWS_PROFILE= KEY=set"
: > "$AWS_LOG"; : > "$NPM_LOG"; : > "$STACK_LOG"
out=$(env -u PTH_AWS_PROFILE -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY PTH_AWS_AUTH=env bash "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" 2>&1); code=$?
if [ "$code" = 4 ]; then pass "role: missing credentials exits 4"; else fail "role: missing credentials exits 4" "exit $code; output: $out"; fi
has "role: missing credentials names the OIDC step" "role credentials are missing"
empty "role: missing credentials makes no aws call" "$AWS_LOG"
empty "role: missing credentials takes no stack" "$STACK_LOG"
last "role: missing credentials RESULT 4 last" "RESULT 4"
for mode in expired refused; do
  out=$(roleenv FAKE_SSO=$mode bash "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" 2>&1); code=$?
  if [ "$code" = 4 ]; then pass "role: $mode credentials exit 4"; else fail "role: $mode credentials exit 4" "exit $code; output: $out"; fi
  has "role: $mode credentials name the role, not sso login" "role credentials expired or were refused"
  if [[ $out == *"aws sso login"* ]]; then fail "role: $mode credentials give no sso-login hint" "$out"; else pass "role: $mode credentials give no sso-login hint"; fi
done
out=$(FAKE_SSO=refused bash "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" 2>&1); code=$?
if [ "$code" = 2 ]; then pass "profile: a refused token stays a resolver error (exit 2)"; else fail "profile: a refused token stays a resolver error (exit 2)" "exit $code; output: $out"; fi
: > "$STACK_LOG"
out=$(roleenv FAKE_SSO_FROM=sts bash "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" 2>&1); code=$?
if [ "$code" = 4 ]; then pass "role: credentials expiring during the stack wait exit 4"; else fail "role: credentials expiring during the stack wait exit 4" "exit $code; output: $out"; fi
has "role: expiry during the wait names the role" "role credentials expired or were refused"
logs "role: expiry during the wait releases the stack" "$STACK_LOG" "released"
out=$(env "${ROLE[@]}" PTH_AWS_AUTH=oidc bash "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" 2>&1); code=$?
if [ "$code" = 64 ]; then pass "role: an unknown PTH_AWS_AUTH exits 64"; else fail "role: an unknown PTH_AWS_AUTH exits 64" "exit $code; output: $out"; fi
has "role: an unknown PTH_AWS_AUTH is named" "PTH_AWS_AUTH"

# --- ecs-service override (PTH_ECS_SERVICE, from pth-sim.yml's ecs-service input)
PTH_ECS_SERVICE="" run "ecsDefaultUnchanged: empty override exits 0" 0 $SVC "$Q" "$QSHA"
logs "ecsDefaultUnchanged: template used" "$AWS_LOG" "ecs list-tasks --cluster cluster-a --service-name svc-example-ecs --desired-status RUNNING"
FAKE_SERVICE=ai-scenario-builder-service GITHUB_REPOSITORY=PlantechHubDev/ai-scenario-builder-service PTH_ECS_SERVICE=prod-ai-scenario-builder-svc run "ecsOverrideUsed: exits 0" 0 ai-scenario-builder-service "$Q" "$QSHA"
logs "ecsOverrideUsed: override reaches ecs list-tasks" "$AWS_LOG" "ecs list-tasks --cluster cluster-a --service-name prod-ai-scenario-builder-svc --desired-status RUNNING"
nologs "ecsOverrideUsed: template not used" "$AWS_LOG" "svc-ai-scenario-builder-ecs"
logs "ecsOverrideUsed: --image short name drops -service" "$NPM_LOG" "--image ai-scenario-builder=registry.example/ai-scenario-builder-service@$Q"
for bad in 'Prod-svc' 'prod_svc' 'prod svc' 'prod/svc' 'prod;svc' '-prod-svc'; do
  PTH_ECS_SERVICE=$bad run "ecsOverrideRejectsBadName: '$bad' exits 64" 64 $SVC "$Q" "$QSHA"
  empty "ecsOverrideRejectsBadName: '$bad' no aws call" "$AWS_LOG"
done

# --- portal mode (PTH_PORTAL_IMAGE=true, from pth-sim.yml's portal-image input). The portal repo is not
# a <short>-service name, so its prod ECS service comes from PTH_ECS_SERVICE (ecs-service input).
# PTH_PORTAL_BUILD (portal-build input): source (default; developer decision 2026-12-14) has
# platform-tests build the portal from the queue commit (PTH_PORTAL_REF=origin/<queue branch>) for the stack, because a
# prod-built portal image carries prod-only settings; image runs env:up on the queue image by digest.
POR=example-portal
portal() { FAKE_SERVICE=$POR GITHUB_REPOSITORY=PlantechHubDev/$POR PTH_ECS_SERVICE=prod-example-portal-svc PTH_PORTAL_IMAGE=true "$@"; }
portal run "portalModeAcceptsNonServiceName: '$POR' exits 0" 0 $POR "$Q" "$QSHA"
last "portalModeAcceptsNonServiceName: RESULT 0 is the last line" "RESULT 0"
logs "portalModeAcceptsNonServiceName: ecs-service names the prod service" "$AWS_LOG" "ecs list-tasks --cluster cluster-a --service-name prod-example-portal-svc --desired-status RUNNING"
logs "portalModeAcceptsNonServiceName: queue digest checked in the portal's repo" "$AWS_LOG" "ecr describe-images --repository-name $POR --image-ids imageDigest=$Q"
logs "portalModeAcceptsNonServiceName: pt-ref in release mode for the portal" "$PT_LOG" "$POR --release $DEPLOYED..$QSHA"
portal run "portalModeBuildsFromQueueCommit (default): exits 0" 0 $POR "$Q" "$QSHA"
logs "portalModeBuildsFromQueueCommit: env:up -- --portal --prod-fleet" "$NPM_LOG" "run env:up -- --portal --prod-fleet"
nologs "portalModeBuildsFromQueueCommit: no --portal-image" "$NPM_LOG" "--portal-image"
nologs "portalModeBuildsFromQueueCommit: no --image" "$NPM_LOG" "--image "
logs "portalModeBuildsFromQueueCommit: PTH_PORTAL_REF is the queue branch on origin" "$NPM_ENV_LOG" "PORTAL_REF=origin/$QREF|"
logs "portalModeBuildsFromQueueCommit: npm test sees the same PTH_PORTAL_REF" "$NPM_ENV_LOG" "TEST PORTAL_REF=origin/$QREF|"
PTH_PORTAL_BUILD=source portal run "portalModeSourceBuild (explicit): exits 0" 0 $POR "$Q" "$QSHA"
logs "portalModeSourceBuild: env:up -- --portal --prod-fleet" "$NPM_LOG" "run env:up -- --portal --prod-fleet"
logs "portalModeSourceBuild: PTH_PORTAL_REF is the queue branch on origin" "$NPM_ENV_LOG" "PORTAL_REF=origin/$QREF|"
MG_HEAD_REF=$QREF PTH_PORTAL_BUILD=source portal run "portalModeSourceBuild (short MG_HEAD_REF): exits 0" 0 $POR "$Q" "$QSHA"
logs "portalModeSourceBuild (short MG_HEAD_REF): same origin ref" "$NPM_ENV_LOG" "PORTAL_REF=origin/$QREF|"
PTH_PORTAL_BUILD=image portal run "portalModeUsesPortalImage (portal-build image): exits 0" 0 $POR "$Q" "$QSHA"
logs "portalModeUsesPortalImage: env:up gets --portal-image <uri>@<digest> --prod-fleet" "$NPM_LOG" "run env:up -- --portal-image registry.example/$POR@$Q --prod-fleet"
nologs "portalModeUsesPortalImage: no --image" "$NPM_LOG" "--image "
nologs "portalModeUsesPortalImage: no --portal source build" "$NPM_LOG" "--portal --"
logs "portalModeUsesPortalImage: no PTH_PORTAL_REF" "$NPM_ENV_LOG" "PORTAL_REF=|"
logs "portalModeUsesPortalImage: npm test sees no PTH_PORTAL_REF" "$NPM_ENV_LOG" "TEST PORTAL_REF=|"
PTH_PORTAL_BUILD=bogus portal run "portalModeBadBuild: unknown portal-build exits 64" 64 $POR "$Q" "$QSHA"
has "portalModeBadBuild: names PTH_PORTAL_BUILD" "PTH_PORTAL_BUILD"
PTH_PORTAL_BUILD=source run "portalBuildWithoutPortalMode: exits 64" 64 $SVC "$Q" "$QSHA"
has "portalBuildWithoutPortalMode: says portal-build needs portal-image" "PTH_PORTAL_IMAGE"
FAKE_SERVICE=$POR GITHUB_REPOSITORY=PlantechHubDev/$POR PTH_PORTAL_IMAGE=true run "portalModeNeedsEcsService: no PTH_ECS_SERVICE exits 64" 64 $POR "$Q" "$QSHA"
has "portalModeNeedsEcsService: names PTH_ECS_SERVICE" "PTH_ECS_SERVICE"
empty "portalModeNeedsEcsService: no aws call" "$AWS_LOG"
portal run "portalModeStillChecksName: bad name exits 64" 64 "Planning_Portal" "$Q" "$QSHA"
PTH_PORTAL_IMAGE=yes run "portalModeBadFlag: PTH_PORTAL_IMAGE not true/false exits 64" 64 $SVC "$Q" "$QSHA"
has "portalModeBadFlag: names PTH_PORTAL_IMAGE" "PTH_PORTAL_IMAGE"
for off in false ""; do
  PTH_PORTAL_IMAGE=$off run "portalModeOffUnchanged ('$off'): exits 0" 0 $SVC "$Q" "$QSHA"
  logs "portalModeOffUnchanged ('$off'): env:up as before" "$NPM_LOG" "run env:up -- --portal --prod-fleet --image example=registry.example/$SVC@$Q"
  nologs "portalModeOffUnchanged ('$off'): no --portal-image" "$NPM_LOG" "--portal-image"
  logs "portalModeOffUnchanged ('$off'): no PTH_PORTAL_REF" "$NPM_ENV_LOG" "PORTAL_REF=|"
  PTH_PORTAL_IMAGE=$off run "portalModeOffUnchanged ('$off'): non-service name still exits 64" 64 "$POR" "$Q" "$QSHA"
done

# --- env:up per service (infrastructure-live#160). upline: the env:up argv from NPM_LOG.
upline() { sed -n 's/^.* | \(run env:up.*\)$/\1/p' "$NPM_LOG"; }
# The running services: env:up argv and environment exactly as before (no MCP mode, no first release).
for s in ai-scenario-builder-service calc-service client-service integration-service orchestration-service setting-service; do
  FAKE_SERVICE=$s GITHUB_REPOSITORY=PlantechHubDev/$s run "unchanged $s: exits 0" 0 $s "$Q" "$QSHA"
  same "unchanged $s: env:up argv byte-identical" "$(upline)" "run env:up -- --portal --prod-fleet --image ${s%-service}=registry.example/$s@$Q"
  logs "unchanged $s: template-derived ECS name" "$AWS_LOG" "ecs list-tasks --cluster cluster-a --service-name svc-${s%-service}-ecs --desired-status RUNNING"
  logs "unchanged $s: env:up gets no PTH_MCP" "$NPM_ENV_LOG" "PTH_MCP=|"
  same "unchanged $s: env:up and test environment lines exact" "$(cat "$NPM_ENV_LOG")" "$(printf '%s\n%s' \
    "DOCKER_HOST=$PTH_DOCKER_HOST PTH_DEMO_DIR=$PTH_DEMO_DIR PTH_AWS_AUTH= AWS_PROFILE=$PTH_AWS_PROFILE KEY= PORTAL_REF=| PTH_MCP=|" \
    "TEST PORTAL_REF=| TEST PTH_MCP=|")"
  nologs "unchanged $s: PTH_MCP never set" "$NPM_ENV_LOG" "PTH_MCP=1"
  nologs "unchanged $s: no describe-services read" "$AWS_LOG" "ecs describe-services"
  nologs "unchanged $s: no master tag lookup" "$AWS_LOG" "imageTag=master"
  if [[ $out == *"FIRST RELEASE MODE"* ]]; then fail "unchanged $s: no FIRST RELEASE MODE" "$out"; else pass "unchanged $s: no FIRST RELEASE MODE"; fi
  logs "unchanged $s: pt-ref in release mode" "$PT_LOG" "$s --release $DEPLOYED..$QSHA"
done

# MCP mode (.github#76): mcp-service runs two phases on one lease. Phase 1 is the general suite on the
# default seed with no MCP overlay (env:up -- --portal --prod-fleet, then npm test, no PTH_MCP). Phase 2
# runs only when phase 1 passed: PTH_MCP=1 env:up with the queue image and --seed mcp-debts, then
# npm run test:mcp. RESULT 0 needs both.
MCP=mcp-service
mcp() { FAKE_SERVICE=$MCP GITHUB_REPOSITORY=PlantechHubDev/$MCP "$@"; }
MCP_UP1="run env:up -- --portal --prod-fleet"
MCP_UP2="run env:up -- --portal --prod-fleet --image mcp=registry.example/$MCP@$Q --seed mcp-debts"
mcp_envlines() { printf '%s\n%s\n%s\n%s' \
  "DOCKER_HOST=$PTH_DOCKER_HOST PTH_DEMO_DIR=$PTH_DEMO_DIR PTH_AWS_AUTH= AWS_PROFILE=$PTH_AWS_PROFILE KEY= PORTAL_REF=| PTH_MCP=|" \
  "TEST PORTAL_REF=| TEST PTH_MCP=|" \
  "DOCKER_HOST=$PTH_DOCKER_HOST PTH_DEMO_DIR=$PTH_DEMO_DIR PTH_AWS_AUTH= AWS_PROFILE=$PTH_AWS_PROFILE KEY= PORTAL_REF=| PTH_MCP=1|" \
  "MCP PTH_MCP=1|"; }
# npmseq: the env:up, test, test:mcp and env:down calls from NPM_LOG, in order, without the cwd.
npmseq() { sed -nE 's/^.* \| (run env:up.*|test .*|run test:mcp.*|run env:down)$/\1/p' "$NPM_LOG"; }
mcp run "mcpNormal: exits 0" 0 $MCP "$Q" "$QSHA"
last "mcpNormal: RESULT 0 is the last line" "RESULT 0"
same "mcpNormal: phase 1 default seed, phase 2 the MCP seed" "$(upline)" "$(printf '%s\n%s' "$MCP_UP1" "$MCP_UP2")"
same "mcpNormal: general suite, then MCP stack and test:mcp, then env:down" "$(npmseq)" \
  "$(printf '%s\n%s\n%s\n%s\n%s' "$MCP_UP1" "test -- --allow-non-master" "$MCP_UP2" "run test:mcp -- --allow-non-master" "run env:down")"
same "mcpNormal: PTH_MCP only on phase 2" "$(cat "$NPM_ENV_LOG")" "$(mcp_envlines)"
logs "mcpNormal: phases recorded" "$STACK_LOG" "phase tests_mcp"
logs "mcpNormal: stack released with 0" "$STACK_LOG" "released 0"
logs "mcpNormal: env:down sees the MCP overlay" "$NPM_LOG" "down-finished PTH_MCP=1|"
logs "mcpNormal: pt-ref in release mode" "$PT_LOG" "$MCP --release $DEPLOYED..$QSHA"
if [[ $out == *"FIRST RELEASE MODE"* ]]; then fail "mcpNormal: no FIRST RELEASE MODE" "$out"; else pass "mcpNormal: no FIRST RELEASE MODE"; fi
nologs "mcpNormal: no describe-services read" "$AWS_LOG" "ecs describe-services"
# Phase 1 fails: fail fast, no MCP phase, RESULT 1, the stack is still cleaned up.
FAKE_TEST_EXIT=1 mcp run "mcpGeneralFails: exits 1" 1 $MCP "$Q" "$QSHA"
last "mcpGeneralFails: RESULT 1 is the last line" "RESULT 1"
nologs "mcpGeneralFails: no MCP env:up" "$NPM_LOG" "--seed mcp-debts"
nologs "mcpGeneralFails: no test:mcp" "$NPM_LOG" "run test:mcp"
logs "mcpGeneralFails: env:down ran" "$NPM_LOG" "run env:down"
logs "mcpGeneralFails: env:down without the MCP overlay" "$NPM_LOG" "down-finished PTH_MCP=|"
logs "mcpGeneralFails: stack released with 1" "$STACK_LOG" "released 1"
# Phase 2 fails: the general suite passed, test:mcp failed: RESULT 1.
FAKE_MCP_EXIT=1 mcp run "mcpPhaseFails: exits 1" 1 $MCP "$Q" "$QSHA"
last "mcpPhaseFails: RESULT 1 is the last line" "RESULT 1"
logs "mcpPhaseFails: general suite ran" "$NPM_LOG" "| test -- --allow-non-master"
logs "mcpPhaseFails: env:down ran" "$NPM_LOG" "run env:down"
logs "mcpPhaseFails: stack released with 1" "$STACK_LOG" "released 1"
logs "mcpPhaseFails: summary says failed" "$GITHUB_STEP_SUMMARY" "fail"
# Phase 2's env:up fails: no test:mcp, RESULT 1.
FAKE_UP_MCP_EXIT=7 mcp run "mcpUpFails: exits 1" 1 $MCP "$Q" "$QSHA"
nologs "mcpUpFails: no test:mcp" "$NPM_LOG" "run test:mcp"
logs "mcpUpFails: env:down ran" "$NPM_LOG" "run env:down"
logs "mcpUpFails: env:down sees the MCP overlay" "$NPM_LOG" "down-finished PTH_MCP=1|"
logs "mcpUpFails: stack released" "$STACK_LOG" "released 7"
last "mcpUpFails: RESULT is the last line" "RESULT 7"
# Phase 1's env:up fails: nothing else runs.
FAKE_UP_EXIT=7 FAKE_UP_MCP_EXIT=0 mcp run "mcpUp1Fails: exits 1" 1 $MCP "$Q" "$QSHA"
nologs "mcpUp1Fails: no tests" "$NPM_LOG" "| test"
nologs "mcpUp1Fails: no MCP env:up" "$NPM_LOG" "--seed mcp-debts"
logs "mcpUp1Fails: env:down ran" "$NPM_LOG" "run env:down"
logs "mcpUp1Fails: stack released" "$STACK_LOG" "released 7"
last "mcpUp1Fails: RESULT is the last line" "RESULT 7"
# A job cancel during test:mcp: the lease trap's env:down sees the overlay and the lease is released.
: > "$NPM_LOG"; : > "$STACK_LOG"; : > "$GITHUB_STEP_SUMMARY"
FAKE_MCP_SLEEP=30 FAKE_SERVICE=$MCP GITHUB_REPOSITORY=PlantechHubDev/$MCP bash "$HERE/pth-sim.sh" $MCP "$Q" "$QSHA" > "$T/term.out" 2>&1 & spid=$!
for _ in $(seq 100); do grep -qF '| run test:mcp' "$NPM_LOG" && break; sleep 0.1; done
kill -TERM "$spid"; wait "$spid"; code=$?; out=$(cat "$T/term.out")
if [ "$code" != 0 ]; then pass "mcpSIGTERM: exits non-zero"; else fail "mcpSIGTERM: exits non-zero" "exit 0; output: $out"; fi
logs "mcpSIGTERM: env:down sees the MCP overlay" "$NPM_LOG" "down-finished PTH_MCP=1|"
logs "mcpSIGTERM: stack released" "$STACK_LOG" "released"
last "mcpSIGTERM: RESULT is the last line" "RESULT 143"
# The run limit during test:mcp: exit 6, the same cleanup.
PTH_SIM_RUN_LIMIT_SECONDS=2 FAKE_MCP_SLEEP=30 mcp run "mcpRunLimit: a run past the limit in test:mcp exits 6" 6 $MCP "$Q" "$QSHA"
logs "mcpRunLimit: env:down sees the MCP overlay" "$NPM_LOG" "down-finished PTH_MCP=1|"
logs "mcpRunLimit: stack released" "$STACK_LOG" "released"
last "mcpRunLimit: RESULT 6 is the last line" "RESULT 6"

# --- MCP-mode run limit (.github#78; stopgap until the EC2 pth-test pools, pth-context platform-ops 0163)
mcp run "mcpLimit: mcp-service with no override exits 0" 0 $MCP "$Q" "$QSHA"
has "mcpLimit: mcp-service gets a 190-minute run limit" "run limit 190 minutes from now"
run "mcpLimit: another service exits 0" 0 $SVC "$Q" "$QSHA"
has "mcpLimit: another service keeps the 150-minute run limit" "run limit 150 minutes from now"
PTH_SIM_RUN_LIMIT_SECONDS=2 FAKE_TEST_SLEEP=30 mcp run "mcpLimit: an explicit limit still wins in MCP mode, exits 6" 6 $MCP "$Q" "$QSHA"
has "mcpLimit: explicit limit is the one logged" "run limit 0 minutes from now"
last "mcpLimit: explicit limit, RESULT 6 is the last line" "RESULT 6"

# --- first release mode: desired 0, no RUNNING task, no :master in ECR
first() { FAKE_NO_TASKS=1 FAKE_DESIRED=0 "$@"; }
first mcp run "firstRelease: exits 0" 0 $MCP "$Q" "$QSHA"
last "firstRelease: RESULT 0 is the last line" "RESULT 0"
has "firstRelease: says FIRST RELEASE MODE" "FIRST RELEASE MODE"
has "firstRelease: gives the reason" "desired count 0, no RUNNING task and $MCP has no :master image in ECR"
logs "firstRelease: step summary says FIRST RELEASE MODE" "$GITHUB_STEP_SUMMARY" "FIRST RELEASE MODE"
logs "firstRelease: desired count read" "$AWS_LOG" "ecs describe-services --cluster cluster-a --services svc-mcp-ecs"
logs "firstRelease: master tag looked up" "$AWS_LOG" "ecr describe-images --repository-name $MCP --image-ids imageTag=master"
nologs "firstRelease: no describe-tasks" "$AWS_LOG" "ecs describe-tasks"
same "firstRelease: pt-ref <svc> master, no --release" "$(cat "$PT_LOG")" "$MCP master"
nologs "firstRelease: deployed-sha not called (no commit lookup)" "$GH_LOG" "/commits/"
logs "firstRelease: queue digest still checked" "$AWS_LOG" "ecr describe-images --repository-name $MCP --image-ids imageDigest=$Q"
same "firstRelease: env:up argv (MCP mode, two phases)" "$(upline)" "$(printf '%s\n%s' "$MCP_UP1" "$MCP_UP2")"
same "firstRelease: PTH_MCP only on phase 2" "$(cat "$NPM_ENV_LOG")" "$(mcp_envlines)"
logs "firstRelease: full test ran" "$NPM_LOG" "test -- --allow-non-master"
logs "firstRelease: test:mcp ran" "$NPM_LOG" "run test:mcp -- --allow-non-master"
logs "firstRelease: stack released with 0" "$STACK_LOG" "released 0"
logs "firstRelease: summary names the platform-tests commit" "$GITHUB_STEP_SUMMARY" "$PTSHA"
logs "firstRelease: summary says no deployed commit" "$GITHUB_STEP_SUMMARY" "none (first release)"
# A non-MCP service in first release mode: env:up exactly as for any service.
first run "firstReleaseOther: exits 0" 0 $SVC "$Q" "$QSHA"
has "firstReleaseOther: says FIRST RELEASE MODE" "FIRST RELEASE MODE"
same "firstReleaseOther: env:up argv unchanged" "$(upline)" "run env:up -- --portal --prod-fleet --image example=registry.example/$SVC@$Q"
nologs "firstReleaseOther: no PTH_MCP" "$NPM_ENV_LOG" "PTH_MCP=1"

# Each guard fails closed: today's "no RUNNING task" resolver error, no npm.
FAKE_NO_TASKS=1 run "guardA: no RUNNING task, desired 1 (default) exits 2" 2 $SVC "$Q" "$QSHA"
has "guardA: today's message" "no RUNNING task for svc-example-ecs"
FAKE_NO_TASKS=1 FAKE_DESIRED=1 mcp run "guardA: mcp-service, desired 1, exits 2" 2 $MCP "$Q" "$QSHA"
has "guardA: mcp today's message" "no RUNNING task for svc-mcp-ecs"
if [[ $out == *"FIRST RELEASE MODE"* ]]; then fail "guardA: no FIRST RELEASE MODE" "$out"; else pass "guardA: no FIRST RELEASE MODE"; fi
nologs "guardA: master tag not needed" "$AWS_LOG" "imageTag=master"
empty "guardA: no pt-ref call" "$PT_LOG"
empty "guardA: no npm call" "$NPM_LOG"
empty "guardA: no stack taken" "$STACK_LOG"
last "guardA: RESULT 2 is the last line" "RESULT 2"
# --- released, not running (.github#94): desired 0, no RUNNING task, but a :master image in ECR.
# The released :master digest is the baseline: its commit is the deployed side of the release range.
FAKE_MASTER=$D first mcp run "releasedNotRunning: exits 0" 0 $MCP "$Q" "$QSHA"
last "releasedNotRunning: RESULT 0 is the last line" "RESULT 0"
has "releasedNotRunning: says RELEASED, NOT RUNNING" "RELEASED, NOT RUNNING"
has "releasedNotRunning: gives the reason" "desired count 0 and no RUNNING task, and $MCP:master is $D"
logs "releasedNotRunning: step summary says RELEASED, NOT RUNNING" "$GITHUB_STEP_SUMMARY" "RELEASED, NOT RUNNING"
if [[ $out == *"FIRST RELEASE MODE"* ]]; then fail "releasedNotRunning: no FIRST RELEASE MODE" "$out"; else pass "releasedNotRunning: no FIRST RELEASE MODE"; fi
logs "releasedNotRunning: desired count read" "$AWS_LOG" "ecs describe-services --cluster cluster-a --services svc-mcp-ecs"
logs "releasedNotRunning: master tag looked up" "$AWS_LOG" "ecr describe-images --repository-name $MCP --image-ids imageTag=master"
nologs "releasedNotRunning: no describe-tasks" "$AWS_LOG" "ecs describe-tasks"
logs "releasedNotRunning: deployed-sha resolves the :master digest's commit" "$GH_LOG" "/commits/"
same "releasedNotRunning: pt-ref over the release range" "$(cat "$PT_LOG")" "$MCP --release $DEPLOYED..$QSHA"
logs "releasedNotRunning: queue digest still checked" "$AWS_LOG" "ecr describe-images --repository-name $MCP --image-ids imageDigest=$Q"
same "releasedNotRunning: env:up argv (MCP mode, two phases)" "$(upline)" "$(printf '%s\n%s' "$MCP_UP1" "$MCP_UP2")"
logs "releasedNotRunning: full test ran" "$NPM_LOG" "test -- --allow-non-master"
logs "releasedNotRunning: test:mcp ran" "$NPM_LOG" "run test:mcp -- --allow-non-master"
logs "releasedNotRunning: summary names the deployed commit" "$GITHUB_STEP_SUMMARY" "$DEPLOYED"
logs "releasedNotRunning: summary labels the commit as released, not running" "$GITHUB_STEP_SUMMARY" "Deployed commit (released \`:master\`, no task running)"
nologs "releasedNotRunning: summary does not say running in prod" "$GITHUB_STEP_SUMMARY" "Deployed commit (running in prod)"
FAKE_MASTER=$D first run "releasedNotRunningOther: a non-MCP service exits 0" 0 $SVC "$Q" "$QSHA"
has "releasedNotRunningOther: says RELEASED, NOT RUNNING" "RELEASED, NOT RUNNING"
same "releasedNotRunningOther: env:up argv unchanged" "$(upline)" "run env:up -- --portal --prod-fleet --image example=registry.example/$SVC@$Q"
# guardC: the master digest must resolve to a commit, as a running digest must; no fallback.
FAKE_MASTER=$D FAKE_COMMIT='' first mcp run "guardC: :master digest with no commit exits 2" 2 $MCP "$Q" "$QSHA"
has "guardC: says the commit cannot be resolved" "cannot resolve the commit of the released :master digest $D"
empty "guardC: no pt-ref call" "$PT_LOG"
empty "guardC: no npm call" "$NPM_LOG"
FAKE_MASTER=sha256:bad first mcp run "guardC: malformed :master digest exits 2" 2 $MCP "$Q" "$QSHA"
if [[ $out == *"RELEASED, NOT RUNNING"* ]]; then fail "guardC: malformed, no RELEASED, NOT RUNNING" "$out"; else pass "guardC: malformed, no RELEASED, NOT RUNNING"; fi
empty "guardC: malformed, no npm call" "$NPM_LOG"
FAKE_SERVICE_MISSING=1 first mcp run "guardA: ECS service not found exits 2" 2 $MCP "$Q" "$QSHA"
has "guardA: not found, today's message" "no RUNNING task for svc-mcp-ecs"
empty "guardA: not found, no npm call" "$NPM_LOG"
FAKE_DESCRIBE_FAIL=1 first mcp run "guardRead: describe-services error exits 2" 2 $MCP "$Q" "$QSHA"
has "guardRead: describe-services error passes the reason on" "AccessDeniedException"
empty "guardRead: describe-services error, no npm call" "$NPM_LOG"
empty "guardRead: describe-services error, no pt-ref call" "$PT_LOG"
FAKE_DESCRIBE_FAIL=sso first mcp run "guardRead: describe-services SSO expiry exits 4" 4 $MCP "$Q" "$QSHA"
has "guardRead: SSO expiry, plain message" "SSO session expired: run aws sso login"
empty "guardRead: SSO expiry, no npm call" "$NPM_LOG"
FAKE_TAG_FAIL=1 first mcp run "guardRead: master tag lookup error exits 2" 2 $MCP "$Q" "$QSHA"
has "guardRead: master tag lookup error says so" "cannot look up $MCP:master in ECR"
empty "guardRead: master tag lookup error, no npm call" "$NPM_LOG"
if [[ $out == *"FIRST RELEASE MODE"* ]]; then fail "guardRead: tag error, no FIRST RELEASE MODE" "$out"; else pass "guardRead: tag error, no FIRST RELEASE MODE"; fi
FAKE_TAG_FAIL=sso first mcp run "guardRead: master tag lookup SSO expiry exits 4" 4 $MCP "$Q" "$QSHA"
empty "guardRead: tag SSO expiry, no npm call" "$NPM_LOG"
PT_EXIT=2 PT_ERR="pt-ref: cannot read platform-tests master head" first mcp run "firstReleasePtRefError: exits 2" 2 $MCP "$Q" "$QSHA"
has "firstReleasePtRefError: no fallback" "no fallback to master"
empty "firstReleasePtRefError: no npm call" "$NPM_LOG"
empty "firstReleasePtRefError: no stack taken" "$STACK_LOG"
last "firstReleasePtRefError: RESULT 2 is the last line" "RESULT 2"
PT_EXIT=0 PT_OUT="" first mcp run "firstReleasePtRefEmpty: exits 2" 2 $MCP "$Q" "$QSHA"
empty "firstReleasePtRefEmpty: no npm call" "$NPM_LOG"
FAKE_QUEUE=sha256:$(printf 'f%.0s' $(seq 64)) first mcp run "firstReleaseQueueDigestUnknown: exits 2" 2 $MCP "$Q" "$QSHA"
has "firstReleaseQueueDigestUnknown: ECR check still runs" "not an image in $MCP"
roleenv FAKE_NO_TASKS=1 FAKE_DESIRED=0 FAKE_SERVICE=$MCP GITHUB_REPOSITORY=PlantechHubDev/$MCP bash "$HERE/pth-sim.sh" $MCP "$Q" "$QSHA" > "$T/role.out" 2>&1; code=$?
same "firstReleaseRole: role credentials, exits 0" "$code" 0

# --- PTH_GH_TOKEN_CMD (K3): a command printing a GitHub token; every gh call gets it as GH_TOKEN
export GH_ENV_LOG=$T/gh-env.log
unset GH_TOKEN PTH_GH_TOKEN_CMD
GITHUB_ACTIONS="" PTH_GH_TOKEN_CMD="printf t0k" run "tokenCmd: set, run passes" 0 $SVC "$Q" "$QSHA"
logs "tokenCmd: gh calls get GH_TOKEN=t0k" "$GH_ENV_LOG" "GH_TOKEN=t0k"
nologs "tokenCmd: no gh call without the token" "$GH_ENV_LOG" "GH_TOKEN=unset"
if [[ $out == *t0k* ]] || grep -q t0k "$GITHUB_STEP_SUMMARY"; then fail "tokenCmd: token never in output or summary" "$out"; else pass "tokenCmd: token never in output or summary"; fi
: > "$GH_ENV_LOG"
# In Actions the script prints one ::add-mask::<token> line (the runner consumes and hides it);
# that is the only line with the token, and the summary never has it.
GITHUB_ACTIONS=true PTH_GH_TOKEN_CMD="printf t0k" run "tokenCmd: in Actions, run passes" 0 $SVC "$Q" "$QSHA"
if printf '%s\n' "$out" | grep -qx '::add-mask::t0k' && ! { printf '%s\n' "$out" | grep t0k | grep -qvx '::add-mask::t0k'; }; then pass "tokenCmd: in Actions, every line with the token is ::add-mask::<token>"; else fail "tokenCmd: in Actions, every line with the token is ::add-mask::<token>" "$out"; fi
if grep -q t0k "$GITHUB_STEP_SUMMARY"; then fail "tokenCmd: in Actions, token not in the summary" "$(cat "$GITHUB_STEP_SUMMARY")"; else pass "tokenCmd: in Actions, token not in the summary"; fi
GITHUB_ACTIONS="" PTH_GH_TOKEN_CMD="printf t0k" run "tokenCmd: outside Actions, no mask line" 0 $SVC "$Q" "$QSHA"
if [[ $out == *add-mask* ]]; then fail "tokenCmd: outside Actions, no mask line" "$out"; else pass "tokenCmd: outside Actions, no mask line text"; fi
: > "$GH_ENV_LOG"
PTH_GH_TOKEN_CMD="echo boom-secret-t0k >&2; exit 1" run "tokenCmd: failing command exits 2" 2 $SVC "$Q" "$QSHA"
has "tokenCmd: failing command says so" "token command failed"
logs "tokenCmd: failing command, summary says GitHub token unavailable" "$GITHUB_STEP_SUMMARY" "GitHub token unavailable"
last "tokenCmd: failing command, RESULT 2 is the last line" "RESULT 2"
empty "tokenCmd: failing command, no gh call" "$GH_LOG"
empty "tokenCmd: failing command, no aws call" "$AWS_LOG"
if [[ $out == *boom-secret* ]]; then fail "tokenCmd: failing command's output not echoed" "$out"; else pass "tokenCmd: failing command's output not echoed"; fi
PTH_GH_TOKEN_CMD="true" run "tokenCmd: empty token exits 2" 2 $SVC "$Q" "$QSHA"
has "tokenCmd: empty token says so" "token command failed"
: > "$GH_ENV_LOG"
run "tokenCmd: unset, gh runs without GH_TOKEN" 0 $SVC "$Q" "$QSHA"
logs "tokenCmd: unset, gh saw no GH_TOKEN" "$GH_ENV_LOG" "GH_TOKEN=unset"
nologs "tokenCmd: unset, gh saw no token value" "$GH_ENV_LOG" "GH_TOKEN=t"
: > "$GH_ENV_LOG"
GH_TOKEN=ambient run "tokenCmd: unset keeps an ambient GH_TOKEN" 0 $SVC "$Q" "$QSHA"
logs "tokenCmd: unset, ambient GH_TOKEN reaches gh" "$GH_ENV_LOG" "GH_TOKEN=ambient"
unset GH_ENV_LOG

# git authenticates with the same token: a process-scoped credential helper in GIT_CONFIG_*, which
# reads GH_TOKEN when git calls it; the token value is never in the config.
export GIT_ENV_LOG=$T/git-env.log
: > "$GIT_ENV_LOG"
GITHUB_ACTIONS="" PTH_GH_TOKEN_CMD="printf t0k" run "tokenCmd git: set, run passes" 0 $SVC "$Q" "$QSHA"
logs "tokenCmd git: credential helper key set" "$GIT_ENV_LOG" "=credential.https://github.com.helper"
logs "tokenCmd git: helper reads GH_TOKEN at call time" "$GIT_ENV_LOG" 'GH_TOKEN'
nologs "tokenCmd git: token value not in the git config" "$GIT_ENV_LOG" "t0k"
helper=$(grep -m1 -A1 -- "^GIT_CONFIG_KEY_1=credential.https://github.com.helper" "$GIT_ENV_LOG" | sed -n 's/^GIT_CONFIG_VALUE_1=//p')
hout=$(GH_TOKEN=t0k bash -c "${helper#!} get" 2>&1)
if [[ $hout == *username=x-access-token* && $hout == *password=t0k* ]]; then pass "tokenCmd git: helper prints the credential from GH_TOKEN"; else fail "tokenCmd git: helper prints the credential from GH_TOKEN" "helper '$helper' printed: $hout"; fi
for verb in store erase; do
  vout=$(GH_TOKEN=t0k bash -c "${helper#!} $verb" 2>&1)
  if [ -z "$vout" ]; then pass "tokenCmd git: helper prints nothing for $verb"; else fail "tokenCmd git: helper prints nothing for $verb" "printed: $vout"; fi
done
# the first entry clears earlier helpers (empty value), the second sets ours
first=$(grep -m1 -n -- "^GIT_CONFIG_KEY_0=credential.https://github.com.helper$" "$GIT_ENV_LOG" | cut -d: -f1)
if [ -n "$first" ] && [ "$(sed -n "$((first+1))p" "$GIT_ENV_LOG")" = "GIT_CONFIG_VALUE_0=" ] && grep -q "^GIT_CONFIG_KEY_1=credential.https://github.com.helper$" "$GIT_ENV_LOG"; then pass "tokenCmd git: empty reset entry comes first, helper second"; else fail "tokenCmd git: empty reset entry comes first, helper second" "$(cat "$GIT_ENV_LOG")"; fi
if [[ $out == *t0k* ]] || grep -q t0k "$GITHUB_STEP_SUMMARY"; then fail "tokenCmd git: token not in output or summary" "$out"; else pass "tokenCmd git: token not in output or summary"; fi
: > "$GIT_ENV_LOG"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=x.y GIT_CONFIG_VALUE_0=z PTH_GH_TOKEN_CMD="printf t0k" run "tokenCmd git: existing GIT_CONFIG_COUNT" 0 $SVC "$Q" "$QSHA"
logs "tokenCmd git: existing entry kept" "$GIT_ENV_LOG" "GIT_CONFIG_KEY_0=x.y"
logs "tokenCmd git: reset entry appended after it" "$GIT_ENV_LOG" "GIT_CONFIG_KEY_1=credential.https://github.com.helper"
logs "tokenCmd git: reset entry has an empty value" "$GIT_ENV_LOG" "GIT_CONFIG_VALUE_1="
logs "tokenCmd git: helper entry follows the reset" "$GIT_ENV_LOG" "GIT_CONFIG_KEY_2=credential.https://github.com.helper"
logs "tokenCmd git: count is old + 2" "$GIT_ENV_LOG" "GIT_CONFIG_COUNT=3"
: > "$GIT_ENV_LOG"
run "tokenCmd git: unset, no GIT_CONFIG added" 0 $SVC "$Q" "$QSHA"
logs "tokenCmd git: unset, count untouched" "$GIT_ENV_LOG" "GIT_CONFIG_COUNT=unset"
nologs "tokenCmd git: unset, no helper" "$GIT_ENV_LOG" "credential"
for bad in abc -1 "1 2" ""; do
  : > "$GIT_ENV_LOG"
  GIT_CONFIG_COUNT=$bad PTH_GH_TOKEN_CMD="printf t0k" run "tokenCmd git: GIT_CONFIG_COUNT='$bad' exits 2" 2 $SVC "$Q" "$QSHA"
  if [ -n "$bad" ]; then has "tokenCmd git: bad GIT_CONFIG_COUNT '$bad' says so" "GIT_CONFIG_COUNT"; fi
done
unset GIT_ENV_LOG

# --- long runs (K3): the token command returns a token valid for 10+ more minutes and refetches by
# itself, so it is called on each use. The stub returns t1 for its first N calls, then t2 (expiry).
cat > "$T/tokstub" <<'STUB'
n=$(( $(cat "$TOKSTUB_COUNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$TOKSTUB_COUNT"
if [ "$n" -le "$TOKSTUB_N" ]; then printf t1; else printf t2; fi
STUB
export TOKSTUB_COUNT=$T/tokstub.count NPM_TOKEN_LOG=$T/npm-token.log
reset_stub() { echo 0 > "$TOKSTUB_COUNT"; : > "$NPM_TOKEN_LOG"; }
export GH_ENV_LOG=$T/gh-env.log GIT_ENV_LOG=$T/git-env.log
# calls: 1 first fetch, 2 queue lookup, then call 3 (deployed-sha.sh's gh) is after the expiry
reset_stub; : > "$GH_ENV_LOG"; : > "$GIT_ENV_LOG"
TOKSTUB_N=2 GITHUB_ACTIONS="" PTH_GH_TOKEN_CMD="bash $T/tokstub" run "refresh: run passes" 0 $SVC "$Q" "$QSHA"
if [ "$(sed -n 1p "$GH_ENV_LOG")" = "GH_TOKEN=t1" ] && [ "$(tail -n 1 "$GH_ENV_LOG")" = "GH_TOKEN=t2" ]; then pass "refresh: gh before the expiry sees t1, gh after it sees t2"; else fail "refresh: gh before the expiry sees t1, gh after it sees t2" "$(cat "$GH_ENV_LOG")"; fi
if [ "$(sed -n 1p "$NPM_TOKEN_LOG")" = "env:up GH_TOKEN=t2" ] && [ "$(tail -n 1 "$NPM_TOKEN_LOG")" = "test GH_TOKEN=t2" ]; then pass "refresh: env:up and tests get a fresh token"; else fail "refresh: env:up and tests get a fresh token" "$(cat "$NPM_TOKEN_LOG")"; fi
if [[ $out == *t1* || $out == *t2* ]] || grep -qE 't1|t2' "$GITHUB_STEP_SUMMARY"; then fail "refresh: neither token printed" "$out"; else pass "refresh: neither token printed"; fi
# the git helper calls the command on each get (never reads or stores a token)
helper=$(grep -A1 -- "^GIT_CONFIG_KEY_1=credential.https://github.com.helper" "$GIT_ENV_LOG" | sed -n 's/^GIT_CONFIG_VALUE_1=//p' | head -n 1)
nologs "refresh: git config holds no token" "$GIT_ENV_LOG" "t1"
nologs "refresh: git config holds no token (t2)" "$GIT_ENV_LOG" "t2"
echo 0 > "$TOKSTUB_COUNT"
g1=$(TOKSTUB_N=1 PTH_GH_TOKEN_CMD="bash $T/tokstub" GH_TOKEN=stale bash -c "${helper#!} get" 2>&1)
g2=$(TOKSTUB_N=1 PTH_GH_TOKEN_CMD="bash $T/tokstub" GH_TOKEN=stale bash -c "${helper#!} get" 2>&1)
if [[ $g1 == *password=t1* && $g2 == *password=t2* && $g2 != *stale* ]]; then pass "refresh: git get calls the command each time (t1 then t2)"; else fail "refresh: git get calls the command each time (t1 then t2)" "g1=$g1 g2=$g2"; fi
g3=$(PTH_GH_TOKEN_CMD="bash $T/tokstub" TOKSTUB_N=0 bash -c "${helper#!} store" 2>&1)
if [ -z "$g3" ]; then pass "refresh: git store prints nothing and does not call the command"; else fail "refresh: git store prints nothing" "$g3"; fi
# in Actions each distinct token is masked once, and only as a mask line
reset_stub
TOKSTUB_N=2 GITHUB_ACTIONS=true PTH_GH_TOKEN_CMD="bash $T/tokstub" run "refresh: in Actions run passes" 0 $SVC "$Q" "$QSHA"
if printf '%s\n' "$out" | grep -qx '::add-mask::t1' && printf '%s\n' "$out" | grep -qx '::add-mask::t2' && ! { printf '%s\n' "$out" | grep 't[12]' | grep -qv '^::add-mask::t[12]$'; }; then pass "refresh: in Actions both tokens are masked and only ::add-mask:: lines carry a token"; else fail "refresh: in Actions both tokens are masked and only ::add-mask:: lines carry a token" "$out"; fi
# MCP mode (.github#76 on #75): phase 2 can start long after phase 1's token, so it gets its own
# fresh token before its env:up and again before test:mcp. tokseq prints tk<n>, a new token per call.
cat > "$T/tokseq" <<'STUB'
n=$(( $(cat "$TOKSTUB_COUNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$TOKSTUB_COUNT"; printf 'tk%s' "$n"
STUB
reset_stub
GITHUB_ACTIONS="" PTH_GH_TOKEN_CMD="bash $T/tokseq" mcp run "mcpToken: run passes" 0 $MCP "$Q" "$QSHA"
last "mcpToken: RESULT 0 is the last line" "RESULT 0"
tl=$(sed -E 's/=tk[0-9]+$//' "$NPM_TOKEN_LOG" | tr '\n' ' ')
same "mcpToken: env:up, test, MCP env:up, test:mcp each log a token" "$tl" "env:up GH_TOKEN test GH_TOKEN env:up GH_TOKEN test:mcp GH_TOKEN "
if [ "$(sed -E 's/^.*=//' "$NPM_TOKEN_LOG" | sort -u | wc -l | tr -d ' ')" = 4 ]; then pass "mcpToken: each of the four calls gets a fresh token"; else fail "mcpToken: each of the four calls gets a fresh token" "$(cat "$NPM_TOKEN_LOG")"; fi
if [[ $out == *tk[0-9]* ]] || grep -qE 'tk[0-9]' "$GITHUB_STEP_SUMMARY"; then fail "mcpToken: no token printed" "$out"; else pass "mcpToken: no token printed"; fi
# tokfail: works until npm test has run, then fails, so the first refresh in phase 2 fails.
cat > "$T/tokfail" <<'STUB'
[ ! -e "$TOKFAIL_MARK" ] || exit 1; printf t0k
STUB
export TOKFAIL_MARK=$T/tokfail.mark; rm -f "$TOKFAIL_MARK"; reset_stub
FAKE_TEST_TOUCH=$TOKFAIL_MARK GITHUB_ACTIONS="" PTH_GH_TOKEN_CMD="bash $T/tokfail" mcp run "mcpToken: failing command before phase 2 fails the run (exit 1)" 1 $MCP "$Q" "$QSHA"
if [[ $out == *"token command failed before the MCP env:up"* ]]; then pass "mcpToken: says the MCP env:up had no token"; else fail "mcpToken: says the MCP env:up had no token" "$out"; fi
last "mcpToken: RESULT 2 is the last line" "RESULT 2"
nologs "mcpToken: no MCP env:up after the token failure" "$NPM_ENV_LOG" "PTH_MCP=1|"
logs "mcpToken: stack released with 2" "$STACK_LOG" "released 2"
unset TOKFAIL_MARK
unset GH_ENV_LOG GIT_ENV_LOG NPM_TOKEN_LOG TOKSTUB_COUNT

# --- gh inside the stack phase (env:up, npm test) gets a fresh token too: a gh shim first on PATH
export TOKSTUB_COUNT=$T/tokstub.count GH_ENV_LOG=$T/gh-env.log
echo 0 > "$TOKSTUB_COUNT"; : > "$GH_ENV_LOG"
# calls: 1 first fetch, 2 queue lookup, 3 deployed-sha, 4 before env:up, 5 before tests, 6 the shim's gh in npm test
FAKE_NPM_GH=1 TOKSTUB_N=5 GITHUB_ACTIONS="" PTH_GH_TOKEN_CMD="bash $T/tokstub" run "shim: run passes" 0 $SVC "$Q" "$QSHA"
if [ "$(tail -n 1 "$GH_ENV_LOG")" = "GH_TOKEN=t2" ]; then pass "shim: gh inside npm test sees the fresh token (t2)"; else fail "shim: gh inside npm test sees the fresh token (t2)" "$(cat "$GH_ENV_LOG")"; fi
if [ "$(cat "$TOKSTUB_COUNT")" = 6 ]; then pass "shim: broker called once per gh call, no recursion (6 calls)"; else fail "shim: broker called once per gh call, no recursion" "calls: $(cat "$TOKSTUB_COUNT")"; fi
if [[ $out == *t1* || $out == *t2* ]] || grep -qE 't1|t2' "$GITHUB_STEP_SUMMARY"; then fail "shim: no token printed" "$out"; else pass "shim: no token printed"; fi
# unset: no wrapper, gh in npm test is the fake gh with no token
: > "$GH_ENV_LOG"
FAKE_NPM_GH=1 run "shim: unset, run passes" 0 $SVC "$Q" "$QSHA"
if [ "$(tail -n 1 "$GH_ENV_LOG")" = "GH_TOKEN=unset" ]; then pass "shim: unset, gh in npm test gets no token"; else fail "shim: unset, gh in npm test gets no token" "$(cat "$GH_ENV_LOG")"; fi
# no real gh: exit 2, nothing else runs. The PATH is a temp dir of symlinks to just the tools the
# script needs before step 1a, so no system dir can supply a gh (ubuntu has /usr/bin/gh).
NOGH=$T/nogh-bin; mkdir -p "$NOGH"
for tool in bash dirname mktemp rm cat env; do ln -sf "$(command -v $tool)" "$NOGH/$tool"; done
if [ -e "$NOGH/gh" ] || PATH=$NOGH command -v gh >/dev/null 2>&1; then fail "shim: no gh on PATH (setup)" "gh still resolvable"; fi
for ga in "" true; do
  out=$(PATH=$NOGH GITHUB_ACTIONS=$ga PTH_GH_TOKEN_CMD="printf t0k" "$NOGH/bash" "$HERE/pth-sim.sh" $SVC "$Q" "$QSHA" 2>&1); code=$?
  if [ "$code" = 2 ] && [[ $out == *"gh not found"* ]]; then pass "shim: no gh on PATH exits 2 gh not found (GITHUB_ACTIONS='$ga')"; else fail "shim: no gh on PATH exits 2 gh not found (GITHUB_ACTIONS='$ga')" "exit $code: $out"; fi
  # the message is on its own line, separate from any mask line
  if printf '%s\n' "$out" | grep -q '^pth-sim: gh not found'; then pass "shim: gh not found is its own message line (GITHUB_ACTIONS='$ga')"; else fail "shim: gh not found is its own message line (GITHUB_ACTIONS='$ga')" "$out"; fi
  last "shim: no gh, RESULT 2 is the last line (GITHUB_ACTIONS='$ga')" "RESULT 2"
done
unset GH_ENV_LOG TOKSTUB_COUNT

# --- the gh shim is on PATH from step 1a: pt-ref and every later gh call get a fresh token
export TOKSTUB_COUNT=$T/tokstub.count GH_ENV_LOG=$T/gh-env.log
echo 0 > "$TOKSTUB_COUNT"; : > "$GH_ENV_LOG"
# broker calls: 1 first fetch, 2 queue lookup (shim), 3 deployed-sha.sh's gh (shim), 4 pt-ref's gh (shim)
FAKE_PTREF_GH=1 TOKSTUB_N=3 GITHUB_ACTIONS="" PTH_GH_TOKEN_CMD="bash $T/tokstub" run "shim early: run passes" 0 $SVC "$Q" "$QSHA"
if [ "$(sed -n 2p "$GH_ENV_LOG")" = "GH_TOKEN=t1" ] && [ "$(sed -n 3p "$GH_ENV_LOG")" = "GH_TOKEN=t2" ]; then pass "shim early: gh in pt-ref gets a fresh token (t2)"; else fail "shim early: gh in pt-ref gets a fresh token (t2)" "$(cat "$GH_ENV_LOG")"; fi
# every token the shim obtains is masked in Actions (stderr of the run, past any 2>file on the gh call)
echo 0 > "$TOKSTUB_COUNT"
FAKE_PTREF_GH=1 TOKSTUB_N=3 GITHUB_ACTIONS=true PTH_GH_TOKEN_CMD="bash $T/tokstub" run "shim mask: in Actions run passes" 0 $SVC "$Q" "$QSHA"
if printf '%s\n' "$out" | grep -qx '::add-mask::t1' && printf '%s\n' "$out" | grep -qx '::add-mask::t2'; then pass "shim mask: the shim masks t1 and t2 in the run's output"; else fail "shim mask: the shim masks t1 and t2 in the run's output" "$out"; fi
# git helper: masks what it obtains, and fails printing nothing on an empty token
echo 0 > "$TOKSTUB_COUNT"; export GIT_ENV_LOG=$T/git-env.log; : > "$GIT_ENV_LOG"
TOKSTUB_N=9 GITHUB_ACTIONS="" PTH_GH_TOKEN_CMD="bash $T/tokstub" run "git helper: run passes" 0 $SVC "$Q" "$QSHA"
helper=$(grep -A1 -- "^GIT_CONFIG_KEY_1=credential.https://github.com.helper" "$GIT_ENV_LOG" | sed -n 's/^GIT_CONFIG_VALUE_1=//p' | head -n 1)
hm=$(PTH_MASK_FD=7 GITHUB_ACTIONS=true TOKSTUB_N=9 PTH_GH_TOKEN_CMD="bash $T/tokstub" bash -c "${helper#!} get" 7>"$T/mask7" 2>&1 >/dev/null)
if [ "$(cat "$T/mask7")" = "::add-mask::t1" ] && [ -z "$hm" ]; then pass "git helper: mask line goes to the mask fd only, in Actions"; else fail "git helper: mask line goes to the mask fd only, in Actions" "mask: $(cat "$T/mask7") stderr: $hm"; fi
hm=$(PTH_MASK_FD=7 GITHUB_ACTIONS="" TOKSTUB_N=9 PTH_GH_TOKEN_CMD="bash $T/tokstub" bash -c "${helper#!} get" 7>"$T/mask7" 2>&1 >/dev/null)
if [ -z "$hm" ] && [ ! -s "$T/mask7" ]; then pass "git helper: no mask line outside Actions"; else fail "git helper: no mask line outside Actions" "$hm $(cat "$T/mask7")"; fi
# no mask fd: the token is written nowhere (not to stderr either)
hall=$(env -u PTH_MASK_FD GITHUB_ACTIONS=true TOKSTUB_N=9 PTH_GH_TOKEN_CMD="bash $T/tokstub" bash -c "${helper#!} get" 2>&1 >/dev/null)
if [ -z "$hall" ]; then pass "git helper: no mask fd, nothing on stderr"; else fail "git helper: no mask fd, nothing on stderr" "$hall"; fi
hout=$(PTH_GH_TOKEN_CMD="true" bash -c "${helper#!} get" 2>&1); hrc=$?
if [ "$hrc" != 0 ] && [ -z "$hout" ]; then pass "git helper: empty token exits non-zero, prints nothing"; else fail "git helper: empty token exits non-zero, prints nothing" "rc=$hrc out=$hout"; fi
unset GIT_ENV_LOG
# the shim temp dir is removed on success and on failure
TMPD=$T/tmpd; mkdir -p "$TMPD"
TMPDIR=$TMPD PTH_GH_TOKEN_CMD="printf t0k" run "shim cleanup: success run passes" 0 $SVC "$Q" "$QSHA"
if [ -z "$(find "$TMPD" -name gh)" ]; then pass "shim cleanup: no gh shim dir left after success"; else fail "shim cleanup: no gh shim dir left after success" "$(find "$TMPD" -name gh)"; fi
TMPDIR=$TMPD FAKE_UP_EXIT=1 PTH_GH_TOKEN_CMD="printf t0k" run "shim cleanup: env:up failure exits 1" 1 $SVC "$Q" "$QSHA"
if [ -z "$(find "$TMPD" -name gh)" ]; then pass "shim cleanup: no gh shim dir left after env:up failure"; else fail "shim cleanup: no gh shim dir left after env:up failure" "$(find "$TMPD" -name gh)"; fi
TMPDIR=$TMPD FAKE_REF_EXIT=1 FAKE_REF_ERR="gh: Not Found (HTTP 404)" PTH_GH_TOKEN_CMD="printf t0k" run "shim cleanup: early exit 5" 5 $SVC "$Q" "$QSHA"
if [ -z "$(find "$TMPD" -name gh)" ]; then pass "shim cleanup: no gh shim dir left after an early exit"; else fail "shim cleanup: no gh shim dir left after an early exit" "$(find "$TMPD" -name gh)"; fi
unset GH_ENV_LOG TOKSTUB_COUNT

# --- the mask channel: a high fd allocated by pth-sim.sh (PTH_MASK_FD), never fd 9, never stderr
export TOKSTUB_COUNT=$T/tokstub.count; echo 0 > "$TOKSTUB_COUNT"
# gh_token_fresh masks every token it exports, through PTH_MASK_FD, and prints nothing else
mo=$(PTH_MASK_FD=7 GITHUB_ACTIONS=true PTH_GH_TOKEN_CMD="printf tx" bash -c ". '$HERE/gh-fresh.sh'; gh_token_fresh" 7>"$T/mask7" 2>&1)
if [ "$(cat "$T/mask7")" = "::add-mask::tx" ] && [ -z "$mo" ]; then pass "mask fd: gh_token_fresh masks the token it exports, on the fd only"; else fail "mask fd: gh_token_fresh masks the token it exports, on the fd only" "mask=$(cat "$T/mask7") out=$mo"; fi
mo=$(env -u PTH_MASK_FD GITHUB_ACTIONS=true PTH_GH_TOKEN_CMD="printf tx" bash -c ". '$HERE/gh-fresh.sh'; gh_token_fresh; echo rc=\$?" 2>&1)
if [ "$mo" = "rc=0" ]; then pass "mask fd: gh_token_fresh with no mask fd writes the token nowhere"; else fail "mask fd: gh_token_fresh with no mask fd writes the token nowhere" "$mo"; fi
# the shim with no mask fd: the token (t2, obtained only by that shim call) is in neither stdout nor stderr
echo 0 > "$TOKSTUB_COUNT"
FAKE_NPM_NOFD=1 TOKSTUB_N=5 GITHUB_ACTIONS=true PTH_GH_TOKEN_CMD="bash $T/tokstub" run "mask fd: no-fd shim run passes" 0 $SVC "$Q" "$QSHA"
if [[ $out == *t2* ]]; then fail "mask fd: shim with no mask fd leaves t2 nowhere" "$out"; else pass "mask fd: shim with no mask fd leaves t2 nowhere"; fi
# a child that uses fd 9 for its own lock sees nothing written to it
echo 0 > "$TOKSTUB_COUNT"; : > "$T/lock9"
FAKE_NPM_LOCK9=$T/lock9 TOKSTUB_N=5 GITHUB_ACTIONS=true PTH_GH_TOKEN_CMD="bash $T/tokstub" run "mask fd: lock-child run passes" 0 $SVC "$Q" "$QSHA"
if [ ! -s "$T/lock9" ]; then pass "mask fd: fd 9 of a child stays empty (masks go to the high fd)"; else fail "mask fd: fd 9 of a child stays empty" "$(cat "$T/lock9")"; fi
if printf '%s\n' "$out" | grep -qx '::add-mask::t2'; then pass "mask fd: the shim's mask still reaches the run output"; else fail "mask fd: the shim's mask still reaches the run output" "$out"; fi

# --- git runs `!` helpers with /bin/sh (dash on Ubuntu: no fds above 9 in `>&N`): the helper must be POSIX
# and write the mask through /dev/fd/N
export TOKSTUB_COUNT=$T/tokstub.count; echo 0 > "$TOKSTUB_COUNT"
if [ -x /bin/dash ]; then
  : > "$T/mask20"
  dout=$(PTH_MASK_FD=20 GITHUB_ACTIONS=true TOKSTUB_N=9 PTH_GH_TOKEN_CMD="bash $T/tokstub" /bin/dash -c "${helper#!} get" 20>"$T/mask20" 2>&1)
  if [[ $dout == *username=x-access-token* && $dout == *password=t* && $dout != *add-mask* ]] && grep -qx '::add-mask::t[0-9]*' "$T/mask20"; then pass "dash: helper prints the credential and the mask lands on fd 20"; else fail "dash: helper prints the credential and the mask lands on fd 20" "out=$dout mask=$(cat "$T/mask20")"; fi
else
  echo "SKIP dash: /bin/dash not present (the dash helper test needs it)"
fi
# old-bash fallback: the highest free fd from 63 down to 10; none free -> unset, never fd 9 or lower
r=$(bash -c ". '$HERE/gh-fresh.sh'; gh_alloc_mask_fd_scan; echo \"[\${PTH_MASK_FD-unset}]\"" 2>&1)
if [ "$r" = "[63]" ]; then pass "fd scan: takes 63 when free"; else fail "fd scan: takes 63 when free" "$r"; fi
fds=""; for i in $(seq 10 63); do fds="$fds $i>&2"; done
r=$(eval "bash -c \". '$HERE/gh-fresh.sh'; gh_alloc_mask_fd_scan; echo \\\"[\\\${PTH_MASK_FD-unset}]\\\"\" $fds" 2>&1)
if [ "$r" = "[unset]" ]; then pass "fd scan: none free from 63 to 10 leaves PTH_MASK_FD unset (no fd 9 or lower)"; else fail "fd scan: none free from 63 to 10 leaves PTH_MASK_FD unset" "$r"; fi
fds=""; for i in $(seq 40 63); do fds="$fds $i>&2"; done
r=$(eval "bash -c \". '$HERE/gh-fresh.sh'; gh_alloc_mask_fd_scan; echo \\\"[\\\${PTH_MASK_FD-unset}]\\\"\" $fds" 2>&1)
if [ "$r" = "[39]" ]; then pass "fd scan: takes the highest free fd (39 with 40-63 busy)"; else fail "fd scan: takes the highest free fd" "$r"; fi


# --- .github#88: a paired platform-tests PR is tested merged onto current master.
# Branches off $PTSHA in the platform-tests "origin", then master moves on.
VT=$PTH_PT_DIR/.worktrees/verify-1
G -C "$T/pt-origin" checkout -q -b paired-behind "$PTSHA"; echo a > "$T/pt-origin/a.txt"; G -C "$T/pt-origin" add a.txt; G -C "$T/pt-origin" commit -q -m "paired change"
P_BEHIND=$(git -C "$T/pt-origin" rev-parse HEAD)
G -C "$T/pt-origin" checkout -q -b paired-conflict "$PTSHA"; echo mine > "$T/pt-origin/c.txt"; G -C "$T/pt-origin" add c.txt; G -C "$T/pt-origin" commit -q -m "paired edits c"
P_CONFLICT=$(git -C "$T/pt-origin" rev-parse HEAD)
G -C "$T/pt-origin" checkout -q master; echo b > "$T/pt-origin/b.txt"; echo theirs > "$T/pt-origin/c.txt"; G -C "$T/pt-origin" add b.txt c.txt; G -C "$T/pt-origin" commit -q -m "master moves on"
MASTER2=$(git -C "$T/pt-origin" rev-parse HEAD)
G -C "$T/pt-origin" checkout -q -b paired-current "$MASTER2"; echo d > "$T/pt-origin/d.txt"; G -C "$T/pt-origin" add d.txt; G -C "$T/pt-origin" commit -q -m "paired, up to date"
P_CURRENT=$(git -C "$T/pt-origin" rev-parse HEAD); G -C "$T/pt-origin" checkout -q master

PT_OUT="$P_BEHIND platform-tests#9 via example-service#1" run "pairedBehindMaster: exits 0" 0 $SVC "$Q" "$QSHA"
same "pairedBehindMaster: the run's HEAD has the paired head and master as parents" "$(git -C "$VT" rev-list --parents -n1 HEAD | cut -d' ' -f2-)" "$P_BEHIND $MASTER2"
logs "pairedBehindMaster: the summary says it merged onto master" "$GITHUB_STEP_SUMMARY" "merged onto master $MASTER2"
PT_OUT="$P_CURRENT platform-tests#9 via example-service#1" run "pairedUpToDate: exits 0" 0 $SVC "$Q" "$QSHA"
same "pairedUpToDate: the run's HEAD is the paired head" "$(git -C "$VT" rev-parse HEAD)" "$P_CURRENT"
nologs "pairedUpToDate: no merge in the summary" "$GITHUB_STEP_SUMMARY" "merged onto master"
PT_OUT="$P_CONFLICT platform-tests#9 via example-service#1" run "pairedConflicts: exits 3" 3 $SVC "$Q" "$QSHA"
has "pairedConflicts: says to update the branch" "conflicts with master: update the branch"
logs "pairedConflicts: stack released" "$STACK_LOG" "released"
nologs "pairedConflicts: no npm ci" "$NPM_LOG" "ci --no-audit"
PT_OUT="$MASTER2 master" run "masterSource: exits 0" 0 $SVC "$Q" "$QSHA"
same "masterSource: the run's HEAD is the pt-ref commit" "$(git -C "$VT" rev-parse HEAD)" "$MASTER2"
# A merge left in progress in the reused worktree (a cancelled run) is cleared by the next run.
git -C "$VT" checkout -q --detach "$P_CONFLICT"; git -C "$VT" -c user.name=t -c user.email=t@example.invalid merge -q --no-edit "$MASTER2" >/dev/null 2>&1
same "staleMergeInWorktree: setup leaves a merge in progress" "$(test -e "$(git -C "$VT" rev-parse --git-dir)/MERGE_HEAD" && echo yes)" yes
PT_OUT="$P_BEHIND platform-tests#9 via example-service#1" run "staleMergeInWorktree: the next run exits 0" 0 $SVC "$Q" "$QSHA"
same "staleMergeInWorktree: HEAD is the fresh merge" "$(git -C "$VT" rev-list --parents -n1 HEAD | cut -d' ' -f2-)" "$P_BEHIND $MASTER2"

# Review round 1: a merge that fails for a reason other than a conflict is a setup error (2), not
# the author's branch (3); and a run that hits the limit still names the merged commit in the summary.
G init -q -b orphan "$T/pt-unrelated"; G -C "$T/pt-unrelated" commit -q --allow-empty -m unrelated
G -C "$T/pt-origin" fetch -q "$T/pt-unrelated" orphan:unrelated
P_UNRELATED=$(git -C "$T/pt-origin" rev-parse unrelated)
PT_OUT="$P_UNRELATED platform-tests#9 via example-service#1" run "pairedUnrelatedHistory: a non-conflict merge failure exits 2" 2 $SVC "$Q" "$QSHA"
if [[ $out == *"conflicts with master"* ]]; then fail "pairedUnrelatedHistory: not blamed on the branch" "says conflict: $out"; else pass "pairedUnrelatedHistory: not blamed on the branch"; fi
PT_OUT="$P_BEHIND platform-tests#9 via example-service#1" PTH_SIM_RUN_LIMIT_SECONDS=2 FAKE_TEST_SLEEP=30 run "pairedRunLimit: exits 6" 6 $SVC "$Q" "$QSHA"
logs "pairedRunLimit: the summary still says it merged onto master" "$GITHUB_STEP_SUMMARY" "merged onto master $MASTER2"

exit $status
