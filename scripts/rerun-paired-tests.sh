#!/usr/bin/env bash
# rerun-paired-tests.sh: re-run only the paired-tests job of a PR's latest ci.yml run, so the
# check re-reads the PR body and the paired platform-tests head. Re-running the one job keeps
# the run's other results, so ci-ok still sees the real build result.
#
# Usage: rerun-paired-tests.sh <owner/repo> <pr-number>
#
# Steps: read the PR's head sha; read .github/workflows/ci.yml at that sha, and stop with a
# notice when it does not call paired-tests.yml (a repo without the check, such as
# planning-portal: platform-tests#137); find the newest ci.yml run for the head (pull_request
# event; one retry when listing fails); wait until that run is completed, polling every
# $PAIRED_TESTS_POLL_INTERVAL seconds (default 60) for up to $PAIRED_TESTS_POLL_TIMEOUT
# seconds (default 3600); then POST a re-run of the job whose name starts with "paired-tests"
# (the caller's job, e.g. "paired-tests / check").
#
# When the POST is refused with HTTP 403 "already running" (another attempt of the run started:
# .github#86), wait for that run again with the same timeout. If its paired-tests job started
# after this script did, the running attempt already re-checked: exit 0 with a notice.
# Otherwise re-run it once. A timeout there, or a second "already running" refusal, is a
# warning, not a failure: the running run owns the result.
#
# Exit: 0 re-run requested or not needed (no paired-tests check, no ci.yml run for the head
#       yet, or the job already re-ran); 1 a ci.yml that calls paired-tests.yml but whose run
#       has no paired-tests job (a wiring bug), the first wait timed out, or an API call failed
#       (with gh's error text); 64 usage.
# Needs gh and jq; gh authenticates through GH_TOKEN (actions: write, contents: read,
# pull-requests: read).
set -uo pipefail

usage() { echo "usage: rerun-paired-tests.sh <owner/repo> <pr-number>" >&2; exit 64; }
die() { echo "::error::rerun-paired-tests: $*"; exit 1; }

[ $# -eq 2 ] || usage
repo=$1 pr=$2
[[ $repo =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$ ]] || usage
[[ $pr =~ ^[0-9]+$ ]] || usage
interval=${PAIRED_TESTS_POLL_INTERVAL:-60}
timeout=${PAIRED_TESTS_POLL_TIMEOUT:-3600}
[[ $interval =~ ^[0-9]+$ ]] && [[ $timeout =~ ^[0-9]+$ ]] \
  || die "PAIRED_TESTS_POLL_INTERVAL and PAIRED_TESTS_POLL_TIMEOUT must be whole seconds"

started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
head_sha=$(gh api "repos/$repo/pulls/$pr" --jq .head.sha) || die "cannot read $repo#$pr"
[[ $head_sha =~ ^[0-9a-f]{40}$ ]] || die "$repo#$pr has no head sha ('$head_sha')"

ci_yml=$(gh api -H "Accept: application/vnd.github.raw" \
  "repos/$repo/contents/.github/workflows/ci.yml?ref=$head_sha") \
  || die "cannot read .github/workflows/ci.yml of $repo at $head_sha"
if ! grep -qE '^[[:space:]]*uses:[[:space:]]*[^#[:space:]]*/paired-tests\.yml@' <<<"$ci_yml"; then
  echo "::notice::rerun-paired-tests: $repo has no paired-tests check (its ci.yml at $head_sha does not call paired-tests.yml); nothing to re-run"
  exit 0
fi

# list_run: prints "<id> <status>" of the newest ci.yml run for the head, or nothing; one
# retry after $interval seconds when the API call fails.
list_run() {
  local q="repos/$repo/actions/workflows/ci.yml/runs?head_sha=$head_sha&event=pull_request"
  local f='.workflow_runs | max_by(.created_at) // empty | "\(.id) \(.status)"'
  gh api "$q" --jq "$f" && return 0
  echo "listing ci.yml runs failed; trying once more in ${interval}s" >&2
  sleep "$interval"
  gh api "$q" --jq "$f"
}

# wait_run: waits until the newest ci.yml run for the head is completed; sets run_id and
# run_status. Returns 2 (run_id/run_status set) when $timeout seconds pass first.
wait_run() {
  local deadline=$(( $(date +%s) + timeout )) run
  while :; do
    run=$(list_run) || die "cannot list ci.yml runs for $repo@$head_sha"
    if [ -z "$run" ]; then
      echo "::notice::rerun-paired-tests: no ci.yml run for $repo#$pr head $head_sha yet; nothing to re-run (the next push runs the check)"
      exit 0
    fi
    read -r run_id run_status <<<"$run"
    [ "$run_status" = completed ] && return 0
    [ "$(date +%s)" -ge "$deadline" ] && return 2
    echo "ci.yml run $run_id is $run_status; checking again in ${interval}s"
    sleep "$interval"
  done
}

# paired_job: prints "<id> <started_at> <run_attempt>" of the run's paired-tests job, or
# nothing; fails when the API call fails (callers die, since it runs in a subshell).
paired_job() {
  gh api "repos/$repo/actions/runs/$run_id/jobs?per_page=100" \
    --jq '[.jobs[] | select(.name | startswith("paired-tests"))] | first // empty
          | "\(.id) \(.started_at // "") \(.run_attempt // "")"'
}

# rerun <job id>: POST the re-run; prints gh's error text and returns 1 when refused.
rerun() { { gh api -X POST "repos/$repo/actions/jobs/$1/rerun" >/dev/null; } 2>&1; }
# busy <gh error text>: true when GitHub refused the re-run because the run is running again.
busy() { [[ $1 == *"already running"* && $1 == *"HTTP 403"* ]]; }

wait_run || die "timed out after ${timeout}s waiting for ci.yml run $run_id ($run_status) of $repo#$pr to complete"
job=$(paired_job) || die "cannot list the jobs of ci.yml run $run_id"
read -r job_id _ _ <<<"$job"
[ -n "$job_id" ] \
  || die "ci.yml run $run_id of $repo#$pr has no paired-tests job; its ci.yml must call paired-tests.yml as a job named paired-tests"

if ! err=$(rerun "$job_id"); then
  busy "$err" || die "cannot re-run job $job_id of ci.yml run $run_id: $err"
  echo "ci.yml run $run_id is already running again ($err); waiting for it"
  if ! wait_run; then
    echo "::warning::rerun-paired-tests: ci.yml run $run_id of $repo#$pr was still $run_status after ${timeout}s; it owns the paired-tests result, so nothing was re-run"
    exit 0
  fi
  job=$(paired_job) || die "cannot list the jobs of ci.yml run $run_id"
  read -r job_id job_started job_attempt <<<"$job"
  [ -n "$job_id" ] \
    || die "ci.yml run $run_id of $repo#$pr has no paired-tests job; its ci.yml must call paired-tests.yml as a job named paired-tests"
  if [[ $job_started > $started ]]; then
    echo "::notice::rerun-paired-tests: paired-tests already re-ran in attempt $job_attempt of ci.yml run $run_id for $repo#$pr"
    exit 0
  fi
  if ! err=$(rerun "$job_id"); then
    busy "$err" || die "cannot re-run job $job_id of ci.yml run $run_id: $err"
    echo "::warning::rerun-paired-tests: ci.yml run $run_id of $repo#$pr started again while this job waited ($err); it owns the paired-tests result, so nothing was re-run"
    exit 0
  fi
fi
echo "::notice::rerun-paired-tests: re-running job $job_id (paired-tests) of ci.yml run $run_id for $repo#$pr"
