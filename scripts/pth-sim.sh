#!/usr/bin/env bash
# pth-sim.sh <service> <sha256:digest> <queue-sha>: the merge queue's prod simulation, run on the
# self-hosted `pth-test` runner (labels self-hosted + pth-test) by pth-sim.yml.
# It runs the full platform-tests suite on the queue image <digest> of <service> (repo and ECR
# name, e.g. example-service) against the images prod is running now (--prod-fleet).
#
# Runner environment (all required, no defaults: the values are set on the runner, never in this
# public repo; a missing one is exit 64 naming every missing one):
#   PTH_ECS_CLUSTER           the prod ECS cluster name
#   PTH_ECS_SERVICE_TEMPLATE  the prod ECS service name, with {short} for <service> minus -service
#   PTH_ECS_SERVICE           optional: the prod ECS service name itself (set by pth-sim.yml's ecs-service
#                             input), used instead of the template; only [a-z0-9-] (else exit 64)
#   PTH_AWS_PROFILE           the read-only AWS SSO profile (not needed with PTH_AWS_AUTH=env)
#   PTH_STACK_LIB             path of the handbook's pth-stack library
#   PT_REF                    path of the handbook's pt-ref
#   PTH_PT_DIR                path of the platform-tests clone (worktrees go in its .worktrees/)
#   PTH_DEMO_DIR              the demo checkout platform-tests builds the portal from
#   PTH_DOCKER_HOST           the Docker daemon socket, as a DOCKER_HOST value
# Optional:
#   PTH_GH_TOKEN_CMD          a command printing a GitHub token valid for at least 10 more minutes; it
#                             caches and refetches itself, and is called on each use (K3; the EC2 sim
#                             pool's broker). Run before every gh call, before env:up and the tests,
#                             and by git's credential helper on each get (step 1a); a failing or empty command is exit 2
#                             "token command failed". Unset: gh and git use the runner's own login.
#
# Portal mode (PTH_PORTAL_IMAGE=true, set by pth-sim.yml's portal-image input): <service> is the
# portal's repo and ECR name, which need not end in -service, and there is no <short> name, so the
# prod ECS service MUST come from PTH_ECS_SERVICE (else exit 64). PTH_PORTAL_BUILD (pth-sim.yml's
# portal-build input) picks how the stack gets the portal:
#   source (default) env:up -- --portal --prod-fleet with PTH_PORTAL_REF=origin/<queue branch>
#                    (origin/gh-readonly-queue/<base>/pr-<n>-<sha>, from MG_HEAD_REF; platform-tests
#                    takes only origin/... refs): platform-tests builds the portal from the queue
#                    commit for the stack. The default because a
#                    prod-built portal image carries prod-only settings (sign-in pool ids, nginx
#                    upstream, RUM ids) and cannot run on a pth-test stack as it is.
#   image            env:up -- --portal-image <registry>/<service>@<digest> --prod-fleet: the queue
#                    image itself, for a portal image built to run on a stack
# Outside portal mode PTH_PORTAL_IMAGE is unset or false and PTH_PORTAL_BUILD MUST be unset (exit 64).
#
# First release mode (infrastructure-live#160): a service that has never been released has no
# RUNNING task and no commit in prod to compare with. Step 2 takes this mode only when all three
# hold, each read-only: (a) the prod ECS service's desiredCount is 0 (ecs describe-services), (b) it
# has no RUNNING task, (c) <service>'s ECR repository has no master tag (ecr-existing-digest.sh).
# It then prints "FIRST RELEASE MODE" and why (stdout and $GITHUB_STEP_SUMMARY), skips the running
# digest and step 3, and takes the platform-tests commit from `pt-ref <service> master` (platform-tests
# master; any pt-ref error is exit 2, no fallback). Everything else runs as in a normal run. Any
# one of (a) or (b) false or unknown keeps the "no RUNNING task" resolver error (exit 2); an AWS read
# error there is exit 4 for credentials, else 2.
#
# Released, not running (.github#94): when (a) and (b) hold but (c) does not, the service was
# released and runs no task by design (for example mcp-service before its start gate). Step 2 then
# prints "RELEASED, NOT RUNNING" and why, takes the released <service>:master digest as the running
# one, and the run goes on exactly as a normal run: step 3 resolves that digest's commit and step 4
# takes `pt-ref <service> --release <commit>..<queue>`. A malformed :master digest, or one whose commit
# can't be resolved, is exit 2 with no fallback. A desired count above 0 with no RUNNING task is
# still exit 2, because that is an outage.
#
# MCP mode (.github#76): for the service named exactly mcp-service (normal and first release runs),
# the run has two phases on the one lease, and RESULT 0 needs both. Phase 1: env:up -- --portal
# --prod-fleet with no mcp image and no PTH_MCP, then npm test: the general suite on the default seed,
# which the MCP seed would change (it adds a household and the mcp-* flags for advisor-a1). Phase 2,
# only when phase 1 passed: PTH_MCP=1 (exported, so the cleanup env:down sees the overlay), env:up
# again with --image mcp=<uri>@<digest> (the usual <short> name) and --seed mcp-debts, then
# npm run test:mcp -- --allow-non-master (platform-tests lib/mcp-stack.ts, scripts/test-mcp.ts).
# Each env:up reads the prod fleet itself, so a prod deploy between the phases is picked up by phase 2.
# Every other service is unchanged.
#
# PTH_AWS_AUTH=env (.github#46, set by pth-sim.yml when the caller passes aws-role-arn): the AWS
# credentials are the read-only pth-sim role's, exported by the workflow's OIDC step. They are
# used as they are, no profile or file on disk can stand in for them, and platform-tests gets the
# same mode (platform-tests#290 or later: an older platform-tests commit ignores PTH_AWS_AUTH and
# looks for the SSO profile). Without it, the runner's SSO profile (PTH_AWS_PROFILE) is used, as before.
#
# Steps, in order:
#   1. Check the arguments, the runner environment, MG_HEAD_REF (the merge_group head_ref, refs/heads/gh-readonly-queue/<base>/pr-<n>-<sha>;
#      the short form without refs/heads/ is accepted too) and
#      GITHUB_REPOSITORY. Then, before SSO, the stack lock or npm, check with gh that the queue
#      entry's branch still exists: a 404 (the queue dropped the entry while the job waited, e.g.
#      for a runner that was offline or asleep) is exit 5, any other gh error exit 2.
#   2. Read the digest prod is RUNNING for <service> the way platform-tests --prod-fleet does
#      (ECS service PTH_ECS_SERVICE_TEMPLATE in PTH_ECS_CLUSTER), and check that <digest> is an
#      image in <service>'s ECR repository. Read-only, through the runner's SSO profile
#      (PTH_AWS_PROFILE). An expired session stops here, before npm or the stack lock. No RUNNING
#      task is exit 2 unless first release mode or released, not running (above) holds.
#   3. deployed-sha.sh: running digest -> the commit prod runs (skipped in first release mode).
#   4. pt-ref <service> --release <deployed>..<queue-sha>: the platform-tests commit (first release
#      mode: pt-ref <service> master). More than one
#      paired platform-tests PR in the range ("split the release") is exit 3; any other pt-ref
#      error is exit 2, never a fallback to master. A paired PR is tested as it would merge: its
#      head merged with the platform-tests master just fetched, a throwaway commit (.github#88);
#      a conflict is exit 3 ("update the branch").
#   5. The handbook's pt-verify block (engineering-handbook testing.md, <!-- cmd:pt-verify -->),
#      with --prod-fleet and the queue image by digest. Differences from the block, each needed
#      for a non-interactive run: pt-ref's commit comes from step 4 (not --here); a busy pool is
#      announced ("waiting for a pth-test stack") before the blocking take; RESULT is printed by
#      this script after the block's subshell has exited, so it comes after the env:down cleanup
#      and stays the last line of the log; after the lease, `aws sts get-caller-identity`
#      re-checks the SSO session (it may expire during a long wait) and ends the run with exit 4;
#      the block runs in the background so INT/TERM/HUP (job cancel or timeout) are forwarded
#      to it and the library's traps release the lease.
#      Run limit (.github#62): the run gets PTH_SIM_RUN_LIMIT_SECONDS (default 9000, 150 minutes;
#      11400, 190 minutes, for mcp-service as a stopgap, .github#78)
#      counted from the stack lease, not from job start, so a wait for a busy pool does not eat
#      the test budget. A watchdog stops the run when the limit passes (exit 6). The job's own
#      timeout-minutes in pth-sim.yml is only a backstop for the wait. A cancel or timeout says
#      in the log whether the run was waiting for a stack or testing.
#   6. A markdown summary to $GITHUB_STEP_SUMMARY (service, queue sha, deployed sha,
#      platform-tests commit, result).
#
# Exit: 0 pass; 1 simulation failed (env:up or tests); 2 resolver or setup error (ECS, ECR,
# deployed sha, pt-ref, stack lease, worktree or npm ci; no RUNNING task outside first release mode); 3 more than one paired platform-tests
# change, or the paired change conflicts with platform-tests master; 4 AWS credentials unavailable (SSO expired, or the role's credentials missing or refused); 5 queue entry gone (its merge-queue branch no longer exists; red, but not a failure of the change: see step 1b); 6 run
# limit reached (PTH_SIM_RUN_LIMIT_SECONDS after the stack lease); 64 usage. Prints "RESULT <rc>" last.
# Retries (.github#87): the ECR lookup of the queue digest and the platform-tests fetch are each
# retried once after PTH_SIM_RETRY_SECONDS (default 30) before they fail; an SSO error is not retried.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER_ENV="PTH_ECS_CLUSTER PTH_ECS_SERVICE_TEMPLATE PTH_AWS_PROFILE PTH_STACK_LIB PT_REF PTH_PT_DIR PTH_DEMO_DIR PTH_DOCKER_HOST"
SSO_ERRORS='Token has expired|refresh failed|SSO session .*(expired|invalid)|sso.*(expired|invalid)|Unable to locate credentials|ExpiredToken|The config profile .* could not be found|Error loading SSO Token'

svc=${1-} digest=${2-} queue=${3-}
deployed="" ptsha="" ptrun="" ptmerged=""

# summary <result text>: the step summary; a no-op outside Actions.
summary() {
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
  {
    echo "### pth-sim: prod simulation"
    echo
    echo "| | |"
    echo "|---|---|"
    echo "| Service | \`${svc:-?}\` |"
    echo "| Queue image | \`${digest:-?}\` |"
    echo "| Queue commit | \`${queue:-?}\` |"
    if [ "${released:-0}" = 1 ]; then
      echo "| Deployed commit (released \`:master\`, no task running) | \`${deployed:-unknown}\` |"
    else
      echo "| Deployed commit (running in prod) | \`${deployed:-unknown}\` |"
    fi
    echo "| platform-tests commit | \`${ptrun:-${ptsha:-unknown}}\`${ptmerged:+ (paired \`$ptsha\` merged onto master $ptmerged)} |"
    echo "| Result | $1 |"
  } >>"$GITHUB_STEP_SUMMARY"
}
# finish <exit> <message>: stop before the run with a plain message, summary and RESULT line.
finish() {
  echo "pth-sim: $2" >&2
  summary "$3"
  echo "RESULT $1"
  exit "$1"
}
usage() { echo "usage: pth-sim.sh <service> <sha256:digest> <queue-sha>" >&2; finish 64 "$1" "usage error"; }

# --- 1. arguments and environment
[ $# -eq 3 ] || usage "expected 3 arguments, got $#"
case "${PTH_PORTAL_IMAGE:-}" in
  true) portal=1 ;;
  false | "") portal=0 ;;
  *) usage "PTH_PORTAL_IMAGE must be true, false or unset (got '${PTH_PORTAL_IMAGE}')" ;;
esac
if [ "$portal" = 1 ]; then
  [[ $svc =~ ^[a-z0-9][a-z0-9-]*$ ]] || usage "service must be the portal's repo/ECR name, [a-z0-9-] (got '$svc')"
  portal_build=${PTH_PORTAL_BUILD:-source}
  [[ $portal_build == image || $portal_build == source ]] || usage "PTH_PORTAL_BUILD must be image or source (got '$portal_build')"
  [ -n "${PTH_ECS_SERVICE:-}" ] || usage "portal mode needs PTH_ECS_SERVICE (pth-sim.yml's ecs-service input): the portal's name gives no {short} for the template"
else
  [[ $svc =~ ^[a-z0-9][a-z0-9-]*-service$ ]] || usage "service must be the repo/ECR name ending in -service (got '$svc')"
  [ -z "${PTH_PORTAL_BUILD:-}" ] || usage "PTH_PORTAL_BUILD is set ('${PTH_PORTAL_BUILD}') but PTH_PORTAL_IMAGE is not true: portal-build needs portal-image"
fi
[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || usage "digest must be sha256:<64 hex> (got '$digest'): the queue image job gave no digest"
[[ $queue =~ ^[0-9a-f]{40}$ ]] || usage "queue sha must be 40 hex (got '$queue')"
limit_default=9000
# STOPGAP (.github#78): MCP mode runs two phases on one lease, which a 150-minute limit does not fit
# (mcp-service#14's queue run: phase 1 74 min, phase 2 about 70; cancelled at test 189 of 205).
# 190 minutes is that measured run plus about 30%. mcp-service only; remove this block, and the
# matching timeout-minutes in pth-sim.yml, when the EC2 pth-test pools land (pth-context
# workstreams/platform-ops/decisions/0163). An explicit PTH_SIM_RUN_LIMIT_SECONDS still wins.
[ "$svc" = mcp-service ] && limit_default=11400
limit=${PTH_SIM_RUN_LIMIT_SECONDS:-$limit_default}
[[ $limit =~ ^[1-9][0-9]*$ ]] || usage "PTH_SIM_RUN_LIMIT_SECONDS must be a positive whole number of seconds (got '$limit')"
retry=${PTH_SIM_RETRY_SECONDS:-30}
[[ $retry =~ ^[0-9]+$ ]] || usage "PTH_SIM_RETRY_SECONDS must be a whole number of seconds (got '$retry')"
case "${PTH_AWS_AUTH:-}" in
  "") ;;
  env) r=""; for v in $RUNNER_ENV; do [ "$v" = PTH_AWS_PROFILE ] || r="$r $v"; done; RUNNER_ENV=${r# } ;;
  *) usage "PTH_AWS_AUTH must be unset or env (got '${PTH_AWS_AUTH}')" ;;
esac
missing=""
for v in $RUNNER_ENV; do [ -n "${!v:-}" ] || missing="$missing $v"; done
[ -z "$missing" ] || usage "the pth-test runner's environment must set:$missing"
[[ $PTH_ECS_SERVICE_TEMPLATE == *"{short}"* ]] || usage "PTH_ECS_SERVICE_TEMPLATE must contain {short} (got '$PTH_ECS_SERVICE_TEMPLATE')"
# The queue entry's branch: GitHub gives the full refs/heads/gh-readonly-queue/... ref; the short
# form is accepted too. Same pattern as queue-pr-number.sh; the API path below uses only this value.
qbranch=${MG_HEAD_REF:-}; qbranch=${qbranch#refs/heads/}
{ [[ $qbranch =~ ^gh-readonly-queue/[A-Za-z0-9._/-]+/pr-[0-9]+-[0-9a-f]{40}$ ]] && [[ $qbranch != *..* ]]; } \
  || usage "MG_HEAD_REF must be the merge_group head_ref, [refs/heads/]gh-readonly-queue/<base>/pr-<n>-<40 hex> (got '${MG_HEAD_REF:-}')"
[[ ${GITHUB_REPOSITORY:-} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage "GITHUB_REPOSITORY must be <owner>/<repo> (got '${GITHUB_REPOSITORY:-}')"
short=""
[ "$portal" = 1 ] || short=${svc%-service}
# Optional: the prod ECS service name, for a service whose name does not follow the template.
[[ -z ${PTH_ECS_SERVICE:-} || ${PTH_ECS_SERVICE} =~ ^[a-z0-9][a-z0-9-]*$ ]] || usage "PTH_ECS_SERVICE must match [a-z0-9-] (got '${PTH_ECS_SERVICE}')"

# Read-only AWS, as platform-tests lib/aws.ts (awsEnv) does: the role's exported credentials with
# PTH_AWS_AUTH=env, else the runner's SSO profile. creds_msg: what exit 4 says for each.
if [ "${PTH_AWS_AUTH:-}" = env ]; then
  unset AWS_PROFILE AWS_DEFAULT_PROFILE
  export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null PTH_AWS_AUTH
  creds_msg() { echo "the pth-sim role credentials expired or were refused (PTH_AWS_AUTH=env; check pth-sim.yml's OIDC step and the role's trust)"; }
  creds_label="AWS role credentials unavailable"
  # A role session the AWS API refuses (bad or revoked token) is a credential fault too.
  SSO_ERRORS="$SSO_ERRORS|InvalidClientTokenId|UnrecognizedClient|SignatureDoesNotMatch|security token included in the request is invalid"
else
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_CREDENTIAL_EXPIRATION
  export AWS_PROFILE=$PTH_AWS_PROFILE
  creds_msg() { echo "SSO session expired: run aws sso login --profile $AWS_PROFILE"; }
  creds_label="AWS SSO expired"
fi
export AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1
if [ "${PTH_AWS_AUTH:-}" = env ] && { [ -z "${AWS_ACCESS_KEY_ID:-}" ] || [ -z "${AWS_SECRET_ACCESS_KEY:-}" ]; }; then
  finish 4 "PTH_AWS_AUTH=env but the role credentials are missing (AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY unset: did pth-sim.yml's OIDC step run?)" "$creds_label"
fi

err=$(mktemp); trap 'rm -f "$err"' EXIT

# --- 1a. GitHub token (optional). PTH_GH_TOKEN_CMD, a runner variable, is a command that prints a
# GitHub token valid for at least 10 more minutes and refetches by itself (contract K3). A run
# outlives one token, so gh_token_fresh (gh-fresh.sh) runs it right before each gh call (1b here,
# deployed-sha.sh) and before env:up and the tests, and git's credential helper runs it on each
# `get`. Unset: gh and git use the runner's own login, as today. The token is never printed: the
# command's stderr is dropped, nothing here echoes it, and in Actions it is masked.
# shellcheck source=scripts/gh-fresh.sh
. "$HERE/gh-fresh.sh"
if [ -n "${PTH_GH_TOKEN_CMD:-}" ]; then
  # The mask channel: a high fd on the run's stderr, exported by number, used by gh_token_fresh, the
  # gh shim and the git helper to print ::add-mask:: lines, and closed at exit. Never a fixed low fd
  # (a child may use fd 9 for its own lock). bash 4.1+ allocates it; older bash takes the highest free one.
  gh_alloc_mask_fd || true
  [ -z "${PTH_MASK_FD:-}" ] || export PTH_MASK_FD
  gh_token_fresh || finish 2 "token command failed: PTH_GH_TOKEN_CMD exited non-zero or printed no token" "GitHub token unavailable"
  # A gh shim directory, first on PATH from here on: every gh call (this script, deployed-sha.sh,
  # pt-ref, env:up, npm test) gets a fresh token however long the run, because the shim runs the command and
  # execs the real gh (resolved once, here, to an absolute path, so the shim cannot call itself).
  real_gh=$(command -v gh) && [[ $real_gh == /* ]] || finish 2 "gh not found: PTH_GH_TOKEN_CMD is set and the stack phase needs a gh to wrap" "GitHub token unavailable"
  gh_shim_dir=$(mktemp -d) || finish 2 "cannot create the gh shim directory" "resolver error"
  trap 'rm -f "$err"; rm -rf "${gh_shim_dir:?}"; [ -z "${PTH_MASK_FD:-}" ] || eval "exec ${PTH_MASK_FD}>&-"' EXIT
  # The shim also masks each token it gets in Actions, on PTH_MASK_FD (the run's own stderr, past the
  # file the gh calls here redirect stderr to). No mask fd: no mask, and nothing else is written.
  # shellcheck disable=SC2016  # the single quotes are intentional: literal shim text, expanded when the shim runs
  printf '%s\n' '#!/usr/bin/env bash' \
    't=$(bash -c "$PTH_GH_TOKEN_CMD" 2>/dev/null) && [ -n "$t" ] || { echo "gh: token command failed" >&2; exit 1; }' \
    'if [ -n "${GITHUB_ACTIONS:-}" ] && [[ ${PTH_MASK_FD:-} =~ ^[0-9]+$ ]]; then { printf "::add-mask::%s\n" "$t" >&"$PTH_MASK_FD"; } 2>/dev/null; fi' \
    "GH_TOKEN=\$t exec $(printf '%q' "$real_gh") \"\$@\"" > "$gh_shim_dir/gh"
  chmod +x "$gh_shim_dir/gh"
  # On PATH from here: pt-ref, deployed-sha.sh and every later gh call get a fresh token.
  export PATH="$gh_shim_dir:$PATH" PTH_GH_SHIM=1
  # GH_TOKEN stays exported for the whole run, the stack phase included (platform-tests needs GitHub
  # read on its private repos during env:up), and is refreshed just before env:up and the tests.
  # git uses the same token through a process-scoped credential helper (git's credential helper, not
  # GH_TOKEN, authenticates the fetch and clones of private repos). The helper runs
  # PTH_GH_TOKEN_CMD when git calls it, only for `get`; the token value is never in the config. Appends to any GIT_CONFIG_*
  # already set. An empty-valued entry first clears helpers from system or global config, then ours.
  if [ -n "${GIT_CONFIG_COUNT+set}" ] && ! [[ ${GIT_CONFIG_COUNT} =~ ^[0-9]+$ ]]; then
    finish 2 "GIT_CONFIG_COUNT must be a non-negative whole number to add the git credential helper (got '${GIT_CONFIG_COUNT}')" "GitHub token unavailable"
  fi
  n=$((10#${GIT_CONFIG_COUNT:-0}))
  export "GIT_CONFIG_KEY_$n=credential.https://github.com.helper" "GIT_CONFIG_VALUE_$n="
  export "GIT_CONFIG_KEY_$((n + 1))=credential.https://github.com.helper"
  export "GIT_CONFIG_VALUE_$((n + 1))=!f() { case \$1 in get) if [ -n \"\$PTH_GH_TOKEN_CMD\" ]; then p=\$(bash -c \"\$PTH_GH_TOKEN_CMD\" 2>/dev/null) || exit 1; else p=\$GH_TOKEN; fi; [ -n \"\$p\" ] || exit 1; if [ -n \"\$GITHUB_ACTIONS\" ] && [ -n \"\$PTH_MASK_FD\" ]; then printf \"::add-mask::%s\\n\" \"\$p\" >>\"/dev/fd/\$PTH_MASK_FD\" 2>/dev/null; fi; echo username=x-access-token; echo \"password=\$p\";; esac; }; f"
  export GIT_CONFIG_COUNT=$((n + 2))
  unset n
fi

# --- 1b. the queue entry still exists. A job that waited for an offline or asleep runner must not start a
# stale simulation: once the queue drops the entry (it failed, timed out or was removed), its
# branch is deleted. Checked before SSO, the stack lock and npm.
if ! gh api "repos/$GITHUB_REPOSITORY/git/ref/heads/$qbranch" >/dev/null 2>"$err"; then
  if grep -q 'HTTP 404' "$err"; then
    # Still exit 5 (red): reporting it as passed would let a token or permission fault, which also
    # 404s, turn the prod simulation off unseen (.github#87, option A rejected). A dropped entry's
    # result is not used by the merge queue, so this only has to say that plainly. It runs before the
    # stack lock and sets no release label, so it counts in neither the stack nor the change failure metrics.
    echo "::notice::queue entry gone: nothing to do; GitHub ignores this run's result (the merge queue builds a new entry)"
    finish 5 "queue entry gone: $GITHUB_REPOSITORY has no branch $qbranch any more (the merge queue dropped this entry); not starting a stale simulation" "skipped: entry gone (not a failure of the change); queue entry gone"
  fi
  finish 2 "cannot look up the queue branch $qbranch in $GITHUB_REPOSITORY: $(head -n 1 "$err")" "resolver error"
fi
# awsj <args...>: one read-only aws call, JSON into $J. Called directly (never inside $(...)) so
# that finish exits the script: SSO trouble is exit 4, anything else 2.
awsj() {
  if J=$(aws "$@" --output json 2>"$err"); then return 0; fi
  if grep -Eqi -- "$SSO_ERRORS" "$err"; then
    finish 4 "$(creds_msg) ($(head -n 1 "$err"))" "$creds_label"
  fi
  finish 2 "aws $1 $2 failed: $(head -n 1 "$err")" "resolver error"
}

# --- 2. what prod runs, and the queue image
ecs=${PTH_ECS_SERVICE_TEMPLATE//\{short\}/$short}
[ -z "${PTH_ECS_SERVICE:-}" ] || ecs=$PTH_ECS_SERVICE
awsj ecs list-tasks --cluster "$PTH_ECS_CLUSTER" --service-name "$ecs" --desired-status RUNNING
arns=$(jq -r '.taskArns[]?' <<<"$J")
first=0 released=0
if [ -z "$arns" ]; then
  # First release mode (infrastructure-live#160): no RUNNING task is a resolver error unless the
  # service has never been released. All three are read here, and any one false or unreadable keeps
  # the error: (a) desiredCount 0, (b) no RUNNING task (above), (c) no :master image in ECR.
  awsj ecs describe-services --cluster "$PTH_ECS_CLUSTER" --services "$ecs"
  desired=$(jq -r 'if (.services | length) == 1 and ((.failures // []) | length) == 0
                   then .services[0].desiredCount // "" else "" end' <<<"$J" 2>/dev/null)
  [ "$desired" = 0 ] || finish 2 "no RUNNING task for $ecs" "resolver error"
  master=$(bash "$HERE/ecr-existing-digest.sh" "$svc" master 2>"$err"); rc=$?
  if [ $rc -ne 0 ]; then
    grep -Eqi -- "$SSO_ERRORS" "$err" && finish 4 "$(creds_msg) ($(head -n 1 "$err"))" "$creds_label"
    finish 2 "cannot look up $svc:master in ECR (ecr-existing-digest.sh exit $rc): $(head -n 1 "$err")" "resolver error"
  fi
  if [ -n "$master" ]; then
    # Released, not running (.github#94): the service was released (its :master image exists) but
    # runs no task by design (desired count 0, for example a start gate). The released :master
    # digest stands in for the running one, so step 3 resolves its commit and step 4 takes the
    # normal release range; nothing else changes. A desired count above 0 never reaches here.
    [[ $master =~ ^sha256:[0-9a-f]{64}$ ]] || finish 2 "$svc:master in ECR has a malformed digest '$master'" "resolver error"
    running=$master
    released=1
    why="RELEASED, NOT RUNNING: $ecs has desired count 0 and no RUNNING task, and $svc:master is $master; its commit is the deployed side of the release range"
    echo "pth-sim: $why"
    [ -z "${GITHUB_STEP_SUMMARY:-}" ] || printf '%s\n\n' "**$why**" >>"$GITHUB_STEP_SUMMARY"
  else
    first=1
    why="FIRST RELEASE MODE: $ecs has desired count 0, no RUNNING task and $svc has no :master image in ECR; platform-tests from master, no deployed commit"
    echo "pth-sim: $why"
    [ -z "${GITHUB_STEP_SUMMARY:-}" ] || printf '%s\n\n' "**$why**" >>"$GITHUB_STEP_SUMMARY"
    deployed="none (first release)"
  fi
else
  # shellcheck disable=SC2086  # one argument per task ARN
  awsj ecs describe-tasks --cluster "$PTH_ECS_CLUSTER" --tasks $arns
  running=$(jq -r --arg suf "/$svc" '.tasks[] | select(.lastStatus == "RUNNING") | .containers[]?
        | select((.image // "") | sub("[@:].*$"; "") | endswith($suf)) | .imageDigest // ""' <<<"$J" | sort -u)
  case $(printf '%s' "$running" | grep -c .) in
    0) finish 2 "no running $svc container with an image digest in $ecs" "resolver error" ;;
    1) ;;
    *) finish 2 "$ecs runs different digests ($(printf '%s' "$running" | tr '\n' ' ')): deployment in progress? re-run when it settles" "resolver error" ;;
  esac
  [[ $running =~ ^sha256:[0-9a-f]{64}$ ]] || finish 2 "$ecs reports a malformed digest '$running'" "resolver error"
fi

# The ECR lookup is retried once after $retry seconds (a throttle or a one-off API error), except
# an SSO error (exit 4 at once) and ImageNotFoundException (the digest is not there: exit 2 at once);
# after the retry the error text is the second attempt's (.github#87).
ecr_digest() { aws ecr describe-images --repository-name "$svc" --image-ids "imageDigest=$digest" --output json >/dev/null 2>"$err"; }
if ! ecr_digest; then
  grep -Eqi -- "$SSO_ERRORS" "$err" && finish 4 "$(creds_msg)" "$creds_label"
  grep -q ImageNotFoundException "$err" \
    && finish 2 "queue digest $digest is not an image in $svc's ECR repository: $(head -n 1 "$err")" "resolver error"
  echo "pth-sim: ECR lookup of $digest failed ($(head -n 1 "$err")); retrying in ${retry}s"
  sleep "$retry"
  ecr_digest || { grep -Eqi -- "$SSO_ERRORS" "$err" && finish 4 "$(creds_msg)" "$creds_label"
                  finish 2 "queue digest $digest is not an image in $svc's ECR repository: $(head -n 1 "$err")" "resolver error"; }
fi
awsj ecr describe-repositories --repository-names "$svc"
uri=$(jq -r '.repositories[0].repositoryUri // empty' <<<"$J")
[[ $uri =~ ^[a-z0-9.-]+/[a-z0-9._-]+$ ]] || finish 2 "ECR repository URI for $svc is missing or malformed (got '$uri')" "resolver error"

# --- 3. the commit prod runs (none in first release mode)
if [ "$first" = 0 ]; then
  deployed=$(bash "$HERE/deployed-sha.sh" "$svc" "$running"); rc=$?
  case $rc in
    0) ;;
    4) finish 4 "$(creds_msg)" "$creds_label" ;;
    *) if [ "$released" = 1 ]; then
         finish 2 "cannot resolve the commit of the released :master digest $running (deployed-sha.sh exit $rc)" "resolver error"
       fi
       finish 2 "cannot resolve the commit of the running digest $running (deployed-sha.sh exit $rc)" "resolver error" ;;
  esac
fi

# --- 4. the platform-tests commit for the release range; in first release mode there is no
# range, so pt-ref's <repo> <branch> form with master (no issue number: platform-tests master)
if [ "$first" = 1 ]; then
  ptref=$("$PT_REF" "$svc" master 2>"$err"); rc=$?
else
  ptref=$("$PT_REF" "$svc" --release "$deployed..$queue" 2>"$err"); rc=$?
fi
if [ $rc -ne 0 ]; then
  if [ $rc -eq 2 ] && grep -q 'split the release' "$err"; then
    finish 3 "more than one paired platform-tests change between prod and the queue commit; ship them in separate queue entries: $(cat "$err")" "more than one paired platform-tests change"
  fi
  finish 2 "pt-ref failed (exit $rc), no fallback to master: $(cat "$err")" "resolver error"
fi
ptsha=${ptref%% *}
[[ $ptsha =~ ^[0-9a-f]{40}$ ]] || finish 2 "pt-ref gave no platform-tests commit (got '$ptref')" "resolver error"
echo "pth-sim: $svc queue $queue (image $digest) vs prod $deployed; platform-tests $ptref"

# --- 5. the run. Mirrors the handbook pt-verify block (engineering-handbook testing.md,
# <!-- cmd:pt-verify -->); see the header for the differences.
state=$(mktemp -d)
(
# shellcheck disable=SC1090  # the pth-stack library, path chosen at run time
. "$PTH_STACK_LIB" || exit 1
up=0
# shellcheck disable=SC2329  # called by the library's exit cleanup
pth_stack_down() { [ "$up" = 1 ] && pth_stack_phase env_down && npm run env:down; }
export PTH_PT_REF="$ptref"
pth_stack_try; t=$?
if [ "$t" = 75 ]; then echo "pth-sim: waiting for a pth-test stack (all busy); the job's timeout bounds the wait, and the run limit starts at the lease"; pth_stack_take
elif [ "$t" != 0 ]; then exit "$t"; fi
# The run limit counts from here. The watchdog below waits for this file, so it is written whole
# and then renamed: it never sees it empty.
date +%s > "$state/leased.new" && mv "$state/leased.new" "$state/leased"
echo "pth-sim: leased pth-test stack ${PTH_STACK:-?}; run limit $((limit / 60)) minutes from now"
# The credentials may have expired while the run waited for a stack: re-check before env:up.
if ! aws sts get-caller-identity --output json >/dev/null 2>"$err"; then
  if grep -Eqi -- "$SSO_ERRORS" "$err"; then : > "$state/sso"; exit 4; fi
  echo "pth-sim: aws sts get-caller-identity failed: $(head -n 1 "$err")" >&2; exit 2
fi
pth_stack_phase prepare
# shellcheck disable=SC2155  # verbatim from the block
export DOCKER_CONFIG="$(mktemp -d)" DOCKER_HOST="$PTH_DOCKER_HOST"
echo '{}' > "$DOCKER_CONFIG/config.json"; ln -s "$HOME/.docker/cli-plugins" "$DOCKER_CONFIG/cli-plugins"
PT="${PTH_PT_DIR}/.worktrees/verify-${PTH_STACK:-1}"; export PTH_DEMO_DIR
# The fetch is retried once after $retry seconds (a dropped connection), with git's error shown (.github#87).
pt_fetch() {
  git -C "${PTH_PT_DIR}" fetch -q origin && return 0
  echo "pth-sim: platform-tests fetch failed; retrying in ${retry}s"; sleep "$retry"
  git -C "${PTH_PT_DIR}" fetch -q origin || { echo "pth-sim: platform-tests fetch failed again; giving up"; return 1; }
}
# A paired platform-tests PR (pt-ref source "platform-tests#N ...") is tested as it would merge: its head
# merged with the platform-tests master just fetched, so goldens another service's deployed change
# already updated on master can't fail it (.github#88). The merge is a throwaway commit, never pushed;
# a conflict is exit 3. A merge left in the reused worktree by a cancelled run is cleared first.
pt_prepare() {
  { [ -e "$PT/.git" ] || git -C "${PTH_PT_DIR}" worktree add -q --detach "$PT" "$ptsha"; } || return 1
  git -C "$PT" merge --abort >/dev/null 2>&1
  git -C "$PT" checkout -q --force --detach "$ptsha" || return 1
  # pt-ref prints "<sha> master" or "<sha> platform-tests#<pr> via <repo>#<issue>" (engineering-handbook
  # tools/pt-ref); only the second is a paired change. If pt-ref ever names a paired change another way,
  # this match must change with it, or the stale-branch failures come back.
  case ${ptref#* } in
    platform-tests#*)
      local m; m=$(git -C "$PT" rev-parse origin/master) || return 1
      if ! git -C "$PT" merge-base --is-ancestor "$m" HEAD; then
        if ! git -C "$PT" -c user.name=pth-sim -c user.email=pth-sim@example.invalid -c commit.gpgsign=false \
            merge -q --no-ff --no-edit -m "pth-sim: ${ptref#* } merged onto master" "$m" >/dev/null 2>&1; then
          # Only real conflicts (a merge in progress) are the branch's; any other merge failure is setup.
          if [ -e "$(git -C "$PT" rev-parse --git-dir)/MERGE_HEAD" ] || [ -n "$(git -C "$PT" ls-files -u)" ]; then
            git -C "$PT" merge --abort >/dev/null 2>&1
            echo "paired ${ptref#* } conflicts with master: update the branch (merge platform-tests master into it)" > "$state/conflict"
            return 3
          fi
          echo "pth-sim: merging platform-tests master into paired ${ptref#* } failed (not a conflict)" >&2
          return 1
        fi
        echo "$m" > "$state/ptmerged"
      fi ;;
  esac
  git -C "$PT" rev-parse HEAD > "$state/ptrun"
}
pt_fetch || exit 1
pt_prepare; prc=$?
[ $prc = 3 ] && exit 3
[ $prc = 0 ] && cd "$PT" && npm ci --no-audit --no-fund || exit 1
: > "$state/ran"
mcp=0
if [ "$portal" = 0 ]; then up_args=(--portal --prod-fleet --image "${short}=${uri}@${digest}")
  # MCP mode (.github#76): phase 1 is the general suite on the default seed with no MCP overlay (an
  # mcp image needs PTH_MCP=1, platform-tests lib/mcp-stack.ts); phase 2 is test:mcp on the MCP stack.
  if [ "$svc" = mcp-service ]; then mcp=1; mcp_up_args=("${up_args[@]}" --seed mcp-debts); up_args=(--portal --prod-fleet); fi
elif [ "$portal_build" = image ]; then up_args=(--portal-image "${uri}@${digest}" --prod-fleet)
else up_args=(--portal --prod-fleet); export PTH_PORTAL_REF="origin/$qbranch"; fi
gh_token_fresh || { echo "pth-sim: token command failed before env:up" >&2; exit 2; }
pth_stack_phase env_up; up=1; npm run env:up -- "${up_args[@]}" && { pth_stack_phase tests; gh_token_fresh || { echo "pth-sim: token command failed before the tests" >&2; exit 2; }; npm test -- --allow-non-master; }; rc=$?
# MCP phase 2 only after phase 1 passed. PTH_MCP is exported, not prefixed, so the lease trap's
# env:down sees the overlay too. Each phase refreshes the token, because phase 1 can outlast it.
if [ "$rc" = 0 ] && [ "$mcp" = 1 ]; then export PTH_MCP=1
  gh_token_fresh || { echo "pth-sim: token command failed before the MCP env:up" >&2; exit 2; }
  pth_stack_phase env_up_mcp
  npm run env:up -- "${mcp_up_args[@]}" && { pth_stack_phase tests_mcp; gh_token_fresh || { echo "pth-sim: token command failed before the MCP tests" >&2; exit 2; }; npm run test:mcp -- --allow-non-master; }; rc=$?
fi
# The run limit covers setup, env:up and the tests, not the teardown that follows.
: > "$state/tested"
pth_stack_exit $rc
) &
# A job cancel or timeout signals this script: pass it on so the library's traps release the
# lease. bash runs a trapped signal only once its foreground child returns, so the subshell's
# direct children (npm) get the TERM too. The subshell is signalled first, so its trap is already
# pending when the child dies and runs before the block's normal exit path.
pid=$!
# stop_run: TERM the run and the children it has now. They are listed before the TERM, because a
# subshell with no trap yet (still waiting for a stack) dies at once and its children would then no
# longer be found by parent; and only those, so the env:down the lease trap starts is not killed.
stop_run() {
  local kids; kids=$(pgrep -P "$pid" 2>/dev/null)
  kill -TERM "$pid" 2>/dev/null
  # shellcheck disable=SC2086  # one argument per pid
  [ -z "$kids" ] || kill -TERM $kids 2>/dev/null
}
# where: what the run was doing, for a cancel or the limit (.github#62).
where() {
  if [ -e "$state/leased" ]; then echo "testing ($(( ($(date +%s) - $(cat "$state/leased")) / 60 )) minutes after the stack lease)"
  else echo "waiting for a pth-test stack"; fi
}
# The watchdog: once the stack is leased, stop the run when the limit passes. The wait before
# the lease is bounded only by the job's timeout. Its sleep runs in the background so that the
# TERM from stop_watchdog ends it at once (bash runs a trap during wait, not during a
# foreground child), and the trap takes that sleep with it.
(
  trap 'kill $(jobs -p) 2>/dev/null; exit 0' TERM
  while [ ! -e "$state/leased" ]; do sleep 1 & wait $!; done
  left=$(( $(cat "$state/leased") + limit - $(date +%s) ))
  [ "$left" -le 0 ] || { sleep "$left" & wait $!; }
  [ ! -e "$state/tested" ] || exit 0
  : > "$state/limit"
  echo "pth-sim: run limit reached: $((limit / 60)) minutes after the stack lease; stopping the run while $(where)" >&2
  stop_run
) & wd=$!
stop_watchdog() { kill -TERM "$wd" 2>/dev/null; wait "$wd" 2>/dev/null; }
# A cancel stops the watchdog first, so the limit cannot later cut short the teardown.
trap 'echo "pth-sim: cancelled (job cancel or timeout) while $(where)" >&2; stop_watchdog; stop_run; wait "$pid"' INT TERM HUP
wait "$pid"; rc=$?
trap - INT TERM HUP
stop_watchdog
# Read before any path below removes $state, so every summary names the commit that ran.
if [ -s "$state/ptrun" ]; then ptrun=$(cat "$state/ptrun"); fi
if [ -s "$state/ptmerged" ]; then ptmerged=$(cat "$state/ptmerged"); fi
if [ -e "$state/limit" ]; then
  rm -rf "$state"
  finish 6 "run limit reached ($((limit / 60)) minutes after the stack lease); the lease was released" "fail: run limit reached ($((limit / 60)) minutes after the lease)"
fi
if [ -e "$state/sso" ]; then
  rm -rf "$state"
  finish 4 "$(creds_msg) (it expired while the run waited for a stack)" "$creds_label"
fi
if [ -e "$state/conflict" ]; then
  msg=$(cat "$state/conflict"); rm -rf "$state"
  finish 3 "$msg" "paired platform-tests change conflicts with master"
fi
if [ ! -e "$state/ran" ]; then
  rm -rf "$state"
  finish 2 "the run did not start (pth-test stack refused or never free, or the platform-tests worktree / npm ci failed; exit $rc)" "setup error (exit $rc)"
fi
rm -rf "$state"
# --- 6. summary, then RESULT last
if [ $rc -eq 0 ]; then summary "pass (0)"; else summary "fail ($rc)"; fi
echo "RESULT $rc"
[ $rc -eq 0 ] || exit 1
