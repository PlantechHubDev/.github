#!/usr/bin/env bash
# Tests dependency-scan.sh's step summary and exit codes with a fake docker (scripts/fixtures/
# dependency-scan-summary/bin) that writes a recorded Trivy report, so no Docker or network is needed.
# The real Trivy runs are in test-dependency-scan.sh.
# Usage: bash scripts/test-dependency-scan-summary.sh   (exit 0 when every case passes)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
FX=$HERE/fixtures/dependency-scan-summary
export PATH="$FX/bin:$PATH"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export DOCKER_LOG=$T/docker.log TRIVY_CACHE_DIR=$T/cache
unset FAKE_TRIVY_REPORT FAKE_TRIVY_EXIT GITHUB_STEP_SUMMARY
mkdir -p "$T/repo"
status=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1: $2"; status=1; }
has()  { if [[ $2 == *"$3"* ]]; then pass "$1"; else fail "$1" "lacks '$3': $2"; fi; }
# scan <name> <want-exit> <report fixture> <trivy exit>: stdout+stderr in $out, the summary in $sum.
scan() {
  local name=$1 want=$2
  : > "$T/summary"
  out=$(FAKE_TRIVY_REPORT=$FX/$3 FAKE_TRIVY_EXIT=$4 GITHUB_STEP_SUMMARY=$T/summary bash "$HERE/dependency-scan.sh" "$T/repo" 2>&1); code=$?
  sum=$(cat "$T/summary")
  if [ "$code" = "$want" ]; then pass "$name"; else fail "$name" "exit $code want $want: $out"; fi
}

scan "findings fail" 1 report-findings.json 1
has "findings: ::error:: for the CVE" "$out" "::error::CVE-2026-0101"
has "findings: summary heading" "$sum" "### Trivy dependency scan"
has "findings: summary row for the CVE" "$sum" "| CVE-2026-0101 | HIGH | semver 7.5.0 | 7.5.2 | package-lock.json |"
has "findings: summary row for the misconfiguration" "$sum" "| AVD-AWS-0086 | HIGH | S3 bucket public access | - | main.tf |"

scan "clean passes" 0 report-clean.json 0
has "clean: summary says clean" "$sum" "clean: 1 target(s) scanned"

scan "nothing to scan passes" 0 report-empty.json 0
has "nothing to scan: summary says so" "$sum" "nothing to scan"

# No GITHUB_STEP_SUMMARY: no file written, same result.
out=$(FAKE_TRIVY_REPORT=$FX/report-clean.json FAKE_TRIVY_EXIT=0 bash "$HERE/dependency-scan.sh" "$T/repo" 2>&1); code=$?
if [ "$code" = 0 ]; then pass "no summary file: still passes"; else fail "no summary file: still passes" "exit $code: $out"; fi

exit $status
