#!/usr/bin/env bash
# Tests vuln-gate.sh inspector and dependabot with the fake aws and gh in
# scripts/fixtures/vuln-gate/bin first on PATH, so nothing touches AWS or GitHub:
#   inspector   the image's Inspector (ECR enhanced scanning) findings: every linux child of an
#               index (attestations skipped), HIGH/CRITICAL ACTIVE findings fail unless an unexpired
#               .trivyignore entry names them; unscanned, timed-out or API errors exit 2
#   dependabot  open HIGH/CRITICAL alerts fail unless the range changes their manifest; gh errors exit 2
# Usage: bash scripts/test-vuln-gate.sh   (exit 0 when every case passes)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
FX=$HERE/fixtures/vuln-gate
export PATH="$FX/bin:$PATH"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
: > "$T/gitconfig"; export GIT_CONFIG_GLOBAL=$T/gitconfig GIT_CONFIG_NOSYSTEM=1
export AWS_LOG=$T/aws.log GH_LOG=$T/gh.log FAKE_ECR_DIR=$T/ecr
unset FAKE_BGI_DENIED FAKE_TAG_MISSING DIG FAKE_SCAN_ERR FAKE_GH_403 FAKE_ALERTS GITHUB_STEP_SUMMARY
A=$(printf 'a%.0s' $(seq 64))   # linux/amd64 child
B=$(printf 'b%.0s' $(seq 64))   # linux/arm64 child
C=$(printf 'c%.0s' $(seq 64))   # attestation manifest
D=$(printf 'd%.0s' $(seq 64))   # the image index (the job's digest)
E=$(printf 'e%.0s' $(seq 64))   # a single-platform image
F=$(printf 'f%.0s' $(seq 64))   # some other image
status=0

pass() { echo "PASS $1"; }
fail() { echo "FAIL $1: $2"; status=1; }
has()    { if [[ $2 == *"$3"* ]]; then pass "$1"; else fail "$1" "lacks '$3': $2"; fi; }
hasnt()  { if [[ $2 == *"$3"* ]]; then fail "$1" "has '$3': $2"; else pass "$1"; fi; }
logs()   { if grep -qF -- "$3" "$2"; then pass "$1"; else fail "$1" "$(basename "$2") lacks '$3': $(cat "$2")"; fi; }
nologs() { if grep -qF -- "$3" "$2"; then fail "$1" "$(basename "$2") has '$3'"; else pass "$1"; fi; }
errors() { local n; n=$(grep -c '^::error::' <<<"$2"); if [ "$n" = "$3" ]; then pass "$1"; else fail "$1" "$n ::error:: lines, want $3: $2"; fi; }

# ecr <manifest fixture>: a fresh fake ECR serving that manifest; no scans yet.
ecr() {
  rm -rf "$FAKE_ECR_DIR"; mkdir -p "$FAKE_ECR_DIR/findings" "$FAKE_ECR_DIR/pending"
  cp "$FX/$1" "$FAKE_ECR_DIR/manifest.json"
}
# f <id> <severity> <status> <package> <version> <fixed-in>: one enhanced finding (real shape, trimmed).
f() {
  jq -n --arg id "$1" --arg sev "$2" --arg st "$3" --arg p "$4" --arg v "$5" --arg fx "$6" '{
    awsAccountId: "111122223333", severity: $sev, status: $st, title: ($id + " - " + $p), type: "PACKAGE_VULNERABILITY",
    findingArn: ("arn:aws:inspector2:us-test-1:111122223333:finding/" + $id),
    packageVulnerabilityDetails: {vulnerabilityId: $id, source: "NVD",
      vulnerablePackages: [{name: $p, version: $v, packageManager: "OS"} + (if $fx == "" then {} else {fixedInVersion: $fx} end)]}}'
}
# scan <hex> <status> [--page TOKEN] [--next TOKEN] [findings JSON...]: the scan result of child <hex>.
scan() {
  local hex=$1 st=$2 page='' next='' file
  shift 2
  while [ "${1-}" = --page ] || [ "${1-}" = --next ]; do
    if [ "$1" = --page ]; then page=$2; else next=$2; fi; shift 2
  done
  file=$FAKE_ECR_DIR/findings/$hex${page:+.$page}.json
  printf '%s\n' "$@" | jq -s --arg st "$st" --arg next "$next" '{registryId: "111122223333",
    repositoryName: "example-service", imageScanStatus: {status: $st, description: "fixture"},
    imageScanFindings: {enhancedFindings: map(select(. != null))}} + (if $next == "" then {} else {nextToken: $next} end)' > "$file"
}
pending() { echo "$2" > "$FAKE_ECR_DIR/pending/$1"; }
# raw <hex> <jq filter>: a scan result of child <hex> written by a jq filter (basic-scan shapes).
raw() { jq -n "$2" > "$FAKE_ECR_DIR/findings/$1.json"; }
# ins <name> <want-exit> [extra args]: run the inspector gate (fast polling) in $T/repo; stdout+stderr in $out.
mkdir -p "$T/repo"
ins() {
  local name=$1 want=$2; shift 2
  : > "$AWS_LOG"
  # --digest: $DIG, else the digest the fixture's image has (sha256:d... when it has none).
  local dig=${DIG:-$(jq -r '.images[0].imageId.imageDigest // empty' "$FAKE_ECR_DIR/manifest.json")}
  out=$(cd "$T/repo" && bash "$HERE/vuln-gate.sh" inspector example-service abc1234 --digest "${dig:-sha256:$D}" \
    --poll-seconds 0 --wait-seconds 0 "$@" 2>&1); code=$?
  if [ "$code" = "$want" ]; then pass "$name"; else fail "$name" "exit $code want $want: $out"; fi
}
clean_two() { ecr index-two-children.json; scan "$A" ACTIVE; scan "$B" ACTIVE; }

# ---------------------------------------------------------------- inspector
clean_two
ins inspector_index_two_children_clean 0
logs "clean: resolves the sha-<7> tag" "$AWS_LOG" "ecr describe-images --repository-name example-service --image-ids imageTag=sha-abc1234"
logs "clean: reads the manifest by the job's digest" "$AWS_LOG" "ecr batch-get-image --repository-name example-service --image-ids imageDigest=sha256:$D"
logs "clean: scans the amd64 child" "$AWS_LOG" "imageDigest=sha256:$A"
logs "clean: scans the arm64 child" "$AWS_LOG" "imageDigest=sha256:$B"
errors "clean: no ::error::" "$out" 0

clean_two; scan "$B" ACTIVE "$(f CVE-2026-0001 HIGH ACTIVE openssl 3.0.1 3.0.2)"
ins inspector_high_finding 1
has "high: names the CVE" "$out" "::error::CVE-2026-0001"
has "high: names the package and version" "$out" "openssl 3.0.1"
has "high: names the fixed-in version" "$out" "fixed in 3.0.2"
errors "high: one ::error:: line" "$out" 1

clean_two; scan "$A" ACTIVE "$(f CVE-2026-0002 CRITICAL ACTIVE zlib 1.2 '')"
ins "inspector_critical_no_fix" 1
has "critical, no fix: says no fix" "$out" "no fixed version"

# The same finding on both children is one error.
clean_two; scan "$A" ACTIVE "$(f CVE-2026-0001 HIGH ACTIVE openssl 3.0.1 3.0.2)"; scan "$B" ACTIVE "$(f CVE-2026-0001 HIGH ACTIVE openssl 3.0.1 3.0.2)"
ins "inspector_same_finding_both_children" 1
errors "same finding on both children: one ::error::" "$out" 1

printf 'CVE-2026-0001 exp:2999-01-01 # waiting on the base image\n' > "$T/ignore-ok"
printf 'CVE-2026-0001 exp:2000-01-01\n' > "$T/ignore-expired"
clean_two; scan "$A" ACTIVE "$(f CVE-2026-0001 HIGH ACTIVE openssl 3.0.1 3.0.2)"
ins inspector_finding_ignored 0 --ignorefile "$T/ignore-ok"
has "ignored: says the exception covered it" "$out" "CVE-2026-0001"
errors "ignored: no ::error::" "$out" 0
ins inspector_finding_ignore_expired 1 --ignorefile "$T/ignore-expired"
has "expired ignore: names the CVE" "$out" "::error::CVE-2026-0001"
# With no --ignorefile, the repo's .trivyignore in the working directory is the list.
cp "$T/ignore-ok" "$T/repo/.trivyignore"
ins "inspector_default_trivyignore" 0
rm "$T/repo/.trivyignore"
printf 'vulnerabilities:\n  - id: CVE-2026-0001\n    expired_at: 2999-01-01\n' > "$T/repo/.trivyignore.yaml"
ins "inspector_default_trivyignore_yaml" 0
# Both present: like dependency-scan.sh (Trivy), only .trivyignore.yaml is read.
printf 'vulnerabilities:\n  - id: CVE-2026-9999\n    expired_at: 2999-01-01\n' > "$T/repo/.trivyignore.yaml"
cp "$T/ignore-ok" "$T/repo/.trivyignore"
ins "inspector_yaml_wins_over_trivyignore" 1
has "yaml wins: the .trivyignore-only entry does not apply" "$out" "::error::CVE-2026-0001"
rm "$T/repo/.trivyignore.yaml" "$T/repo/.trivyignore"
ins "inspector_missing_ignorefile_fails" 2 --ignorefile "$T/no-such-file"
# Trivy reads exp: as midnight UTC, so an entry expires on its own day: not accepted today.
printf 'CVE-2026-0001 exp:%s\n' "$(date -u +%Y-%m-%d)" > "$T/ignore-today"
ins "inspector_ignore_expiring_today_not_accepted" 1 --ignorefile "$T/ignore-today"
has "expiring today: the finding fails" "$out" "::error::CVE-2026-0001"
printf 'CVE-2026-0001 exp:2026-12-21\nCVE-2026-0002 exp:2026-12-22\n' > "$T/ignore-days"
out=$(bash "$HERE/vuln-gate.sh" unexpired_ids "$T/ignore-days" 2026-12-21 2>&1 | tr '\n' ' ')
if [ "$out" = "CVE-2026-0002 " ]; then pass "unexpired_ids: an entry expiring today is expired"; else fail "unexpired_ids: an entry expiring today is expired" "got '$out'"; fi
# A yaml entry scoped by paths: or purls: accepts the finding only there for Trivy: never image-wide.
cat > "$T/ignore-scoped.yaml" <<'YAML'
vulnerabilities:
  - id: CVE-2026-0001
    paths:
      - "web/package-lock.json"
    expired_at: 2999-01-01
  - id: CVE-2026-0002
    purls: ["pkg:npm/zlib@1.2"]
    expired_at: 2999-01-01
  - id: CVE-2026-0003
    expired_at: 2999-01-01
YAML
out=$(bash "$HERE/vuln-gate.sh" unexpired_ids "$T/ignore-scoped.yaml" 2026-12-21 2>&1 | tr '\n' ' ')
if [ "$out" = "CVE-2026-0003 " ]; then pass "unexpired_ids: scoped yaml entries are skipped"; else fail "unexpired_ids: scoped yaml entries are skipped" "got '$out'"; fi
clean_two; scan "$A" ACTIVE "$(f CVE-2026-0001 HIGH ACTIVE openssl 3.0.1 3.0.2)" "$(f CVE-2026-0002 HIGH ACTIVE zlib 1.2 1.3)"
ins "inspector_scoped_ignore_not_image_wide" 1 --ignorefile "$T/ignore-scoped.yaml"
has "scoped paths: entry does not accept" "$out" "::error::CVE-2026-0001"
has "scoped purls: entry does not accept" "$out" "::error::CVE-2026-0002"

clean_two; scan "$A" ACTIVE "$(f CVE-2026-0003 MEDIUM ACTIVE busybox 1.37.0 1.37.0-r35)" "$(f CVE-2026-0004 LOW ACTIVE musl 1.2 1.3)"
ins "inspector_medium_ignored" 0
hasnt "medium: not named" "$out" "CVE-2026-0003"
clean_two; scan "$A" ACTIVE "$(f CVE-2026-0005 HIGH INACTIVE curl 8.0 8.1)" "$(f CVE-2026-0006 CRITICAL SUPPRESSED curl 8.0 8.1)"
ins "inspector_inactive_suppressed_ignored" 0
hasnt "suppressed: not named" "$out" "CVE-2026-0006"

clean_two; scan "$A" COMPLETE
ins "inspector_complete_passes" 0

ecr index-two-children.json; scan "$A" ACTIVE; scan "$B" IN_PROGRESS
ins inspector_pending_timeout 2 --wait-seconds 1
has "pending timeout: names the status" "$out" "IN_PROGRESS"
ecr index-two-children.json; scan "$A" ACTIVE; scan "$B" PENDING
ins "inspector_pending_status_timeout" 2
has "PENDING timeout: names the status" "$out" "PENDING"
# Not scanned yet (ScanNotFoundException) is waited on like IN_PROGRESS.
ecr index-two-children.json; scan "$A" ACTIVE
ins "inspector_scan_not_found_timeout" 2 --wait-seconds 1
has "scan not found: says so" "$out" "ScanNotFoundException"
# Polling: two IN_PROGRESS answers, then ACTIVE, inside the wait.
clean_two; pending "$B" 2
ins "inspector_polls_until_active" 0 --wait-seconds 30
n=$(grep -c "imageDigest=sha256:$B" "$AWS_LOG")
if [ "$n" = 3 ]; then pass "polls: three calls for the pending child"; else fail "polls: three calls for the pending child" "$n calls"; fi

ecr index-with-attestation.json; scan "$A" ACTIVE
ins inspector_skips_attestation 0
nologs "attestation: never scanned" "$AWS_LOG" "imageDigest=sha256:$C"

ecr index-two-children.json; scan "$A" ACTIVE; scan "$B" UNSUPPORTED_IMAGE
ins inspector_unsupported_fails 2
has "unsupported: names the status" "$out" "UNSUPPORTED_IMAGE"
for st in SCAN_ELIGIBILITY_EXPIRED FAILED; do
  ecr index-two-children.json; scan "$A" ACTIVE; scan "$B" "$st"
  ins "inspector_${st}_fails" 2
  has "$st: names the status" "$out" "$st"
done

clean_two; scan "$A" ACTIVE --next TOKEN-1 "$(f CVE-2026-0007 MEDIUM ACTIVE a 1 2)"
scan "$A" ACTIVE --page TOKEN-1 "$(f CVE-2026-0008 HIGH ACTIVE libxml2 2.9 2.10)"
ins inspector_paginates 1
logs "paginates: asks for the next page" "$AWS_LOG" "--next-token TOKEN-1"
has "paginates: page-2 finding fails" "$out" "::error::CVE-2026-0008"

ecr single-manifest.json; scan "$E" ACTIVE "$(f CVE-2026-0009 HIGH ACTIVE glibc 2.36 2.37)"
ins "inspector_single_platform_manifest" 1
logs "single platform: scans the image itself" "$AWS_LOG" "imageDigest=sha256:$E"
has "single platform: names the CVE" "$out" "::error::CVE-2026-0009"

# The job's digest is what is scanned: the tag must resolve to it.
clean_two; echo "sha256:$F" > "$FAKE_ECR_DIR/tag-digest"
ins "inspector_tag_digest_mismatch" 2
has "tag mismatch: names the tag's digest" "$out" "sha256:$F"
has "tag mismatch: names the job's digest" "$out" "sha256:$D"
nologs "tag mismatch: scans nothing" "$AWS_LOG" "describe-image-scan-findings"
clean_two
FAKE_TAG_MISSING=1 ins "inspector_tag_missing" 2
has "tag missing: names the tag" "$out" "sha-abc1234"

# Basic scanning (status COMPLETE, results in .findings) is not what this gate reads: fail closed.
ecr index-two-children.json; scan "$B" ACTIVE
raw "$A" '{imageScanStatus: {status: "COMPLETE"}, imageScanFindings: {findingSeverityCounts: {HIGH: 1},
  findings: [{name: "CVE-2026-0010", severity: "HIGH", attributes: [{key: "package_name", value: "openssl"}]}]}}'
ins "inspector_basic_scan_findings_fail" 2
has "basic findings: says basic scanning" "$out" "basic scanning"
has "basic findings: an ::error::" "$out" "::error::"
ecr index-two-children.json; scan "$B" ACTIVE
raw "$A" '{imageScanStatus: {status: "COMPLETE"}, imageScanFindings: {findingSeverityCounts: {CRITICAL: 2}}}'
ins "inspector_severity_counts_without_findings_fail" 2
has "counts only: names the counts" "$out" "CRITICAL"
# Counts that the enhanced findings account for (a SUPPRESSED HIGH) are fine.
ecr index-two-children.json; scan "$B" ACTIVE
raw "$A" "{imageScanStatus: {status: \"ACTIVE\"}, imageScanFindings: {findingSeverityCounts: {HIGH: 1},
  enhancedFindings: [$(f CVE-2026-0011 HIGH SUPPRESSED curl 8.0 8.1)]}}"
ins "inspector_counts_with_enhanced_findings_pass" 0
for bad in '"2"' '1.5' '-1' '"x"'; do
  ecr index-two-children.json; scan "$B" ACTIVE
  raw "$A" "{imageScanStatus: {status: \"ACTIVE\"}, imageScanFindings: {findingSeverityCounts: {HIGH: $bad}, enhancedFindings: []}}"
  ins "inspector_bad_severity_count_$bad" 2
  has "bad count $bad: says so" "$out" "not whole numbers"
done
ecr index-two-children.json; scan "$B" ACTIVE
raw "$A" '{imageScanStatus: {status: "ACTIVE"}, imageScanFindings: "not an object"}'
ins "inspector_unreadable_scan_body" 2

# A finding with no vulnerability id and no title keeps its other fields in place.
clean_two
scan "$A" ACTIVE "$(f X HIGH ACTIVE pkgz 1.0 1.1 | jq -c 'del(.packageVulnerabilityDetails.vulnerabilityId, .title)')"
ins "inspector_finding_without_id" 1
has "no id: package, version and fix in place" "$out" "(HIGH) in pkgz 1.0: fixed in 1.1"

ecr image-not-found.json
ins "inspector_image_not_found" 2
has "image not found: says so" "$out" "sha-abc1234"
# The tag resolves but batch-get-image by digest returns nothing.
ecr image-not-found.json; echo "sha256:$D" > "$FAKE_ECR_DIR/tag-digest"
ins "inspector_digest_manifest_missing" 2
has "digest manifest missing: shows the failure" "$out" "no image: ImageTagDoesNotMatchDigest"
clean_two
FAKE_BGI_DENIED=1 ins "inspector_batch_get_image_denied" 2
FAKE_SCAN_ERR=AccessDeniedException ins "inspector_scan_denied" 2
has "scan denied: shows the error" "$out" "AccessDeniedException"

# Step summary.
clean_two; scan "$B" ACTIVE "$(f CVE-2026-0001 HIGH ACTIVE openssl 3.0.1 3.0.2)"
: > "$T/summary"
GITHUB_STEP_SUMMARY=$T/summary ins "inspector_summary_run" 1
logs "summary: lists the finding" "$T/summary" "CVE-2026-0001"

: > "$AWS_LOG"
out=$(bash "$HERE/vuln-gate.sh" inspector example-service 2>&1); code=$?
if [ "$code" = 64 ]; then pass "inspector usage: missing sha"; else fail "inspector usage: missing sha" "exit $code: $out"; fi
out=$(bash "$HERE/vuln-gate.sh" inspector example-service abc1234 --wait-seconds x 2>&1); code=$?
if [ "$code" = 64 ]; then pass "inspector usage: bad wait"; else fail "inspector usage: bad wait" "exit $code: $out"; fi
out=$(bash "$HERE/vuln-gate.sh" inspector 'bad repo' abc1234 2>&1); code=$?
if [ "$code" = 64 ]; then pass "inspector usage: bad repository"; else fail "inspector usage: bad repository" "exit $code: $out"; fi
out=$(bash "$HERE/vuln-gate.sh" inspector example-service abc1234 --wait-seconds 0 2>&1); code=$?
if [ "$code" = 64 ]; then pass "inspector usage: no --digest"; else fail "inspector usage: no --digest" "exit $code: $out"; fi
out=$(bash "$HERE/vuln-gate.sh" inspector example-service abc1234 --digest sha256:xyz 2>&1); code=$?
if [ "$code" = 64 ]; then pass "inspector usage: bad --digest"; else fail "inspector usage: bad --digest" "exit $code: $out"; fi
# bounded <args>: vuln-gate.sh with a 10 s watchdog (an option with no value must not loop); output in $out.
bounded() {
  bash "$HERE/vuln-gate.sh" "$@" > "$T/bounded" 2>&1 & local p=$!
  ( sleep 10; kill "$p" 2>/dev/null ) & local w=$!
  wait "$p"; code=$?; kill "$w" 2>/dev/null; wait "$w" 2>/dev/null; out=$(cat "$T/bounded")
}
for opt in --digest --wait-seconds --poll-seconds --ignorefile; do
  bounded inspector example-service abc1234 "$opt"
  if [ "$code" = 64 ]; then pass "inspector usage: $opt with no value"; else fail "inspector usage: $opt with no value" "exit $code: $out"; fi
done

# ---------------------------------------------------------------- dependabot
R=$T/git; mkdir -p "$R"
G() { git -C "$R" -c user.name=t -c user.email=t@example.test "$@"; }
G init -q
echo '{}' > "$R/package-lock.json"; echo x > "$R/README.md"
G add -A; G commit -q -m "chore: base"
BASE=$(G rev-parse HEAD)
echo '{"v":2}' > "$R/package-lock.json"
G add -A; G commit -q -m "fix(deps): bump semver"
HEAD=$(G rev-parse HEAD)
echo y > "$R/README.md"; G add -A; G commit -q -m "docs: readme"
DOCS=$(G rev-parse HEAD)

# dep <name> <want-exit> <range>
dep() {
  local name=$1 want=$2 range=$3
  : > "$GH_LOG"
  out=$(cd "$R" && bash "$HERE/vuln-gate.sh" dependabot PlantechHubDev/example-service "$range" 2>&1); code=$?
  if [ "$code" = "$want" ]; then pass "$name"; else fail "$name" "exit $code want $want: $out"; fi
}

FAKE_ALERTS="$FX/alerts-none.json" dep dependabot_none 0 "$HEAD..$DOCS"
logs "none: asks for open high/critical alerts, paginated" "$GH_LOG" \
  "api --paginate repos/PlantechHubDev/example-service/dependabot/alerts?state=open&severity=high,critical&per_page=100"
errors "none: no ::error::" "$out" 0

FAKE_ALERTS="$FX/alerts-high.json" dep dependabot_open_high 1 "$HEAD..$DOCS"
has "open high: names the alert number" "$out" "#14"
has "open high: names the GHSA" "$out" "GHSA-rfgr-cjwv-66j6"
has "open high: names the CVE" "$out" "CVE-2026-137201"
has "open high: names the package" "$out" "semver"
has "open high: names the manifest" "$out" "package-lock.json"
errors "open high: one ::error::" "$out" 1

FAKE_ALERTS="$FX/alerts-high.json" dep dependabot_alert_on_changed_manifest 0 "$BASE..$HEAD"
has "changed manifest: says the fix is in flight" "$out" "#14"
errors "changed manifest: no ::error::" "$out" 0

FAKE_GH_403=1 dep dependabot_403 2 "$HEAD..$DOCS"
has "403: shows gh's error" "$out" "Dependabot alerts are disabled"
has "403: an ::error:: line" "$out" "::error::"

FAKE_ALERTS="$FX/alerts-page1.json $FX/alerts-page2.json" dep dependabot_paginates 1 "$HEAD..$DOCS"
has "paginates: page-1 alert" "$out" "#21"
has "paginates: page-2 alert" "$out" "#22"
has "paginates: page-2 GHSA without a CVE" "$out" "GHSA-dddd-eeee-ffff (HIGH) in npm lodash (web/package-lock.json)"
errors "paginates: two ::error:: lines" "$out" 2

# A GHSA-only advisory (no CVE id): the empty field must not shift the others.
FAKE_ALERTS="$FX/alerts-nocve.json" dep "dependabot_no_cve_fails" 1 "$HEAD..$DOCS"
has "no CVE: severity, ecosystem, package and manifest in place" "$out" \
  "::error::Dependabot alert #31 GHSA-mmmm-nnnn-pppp (HIGH) in npm lodash (package-lock.json) is open"
FAKE_ALERTS="$FX/alerts-nocve.json" dep "dependabot_no_cve_changed_manifest_skips" 0 "$BASE..$HEAD"
errors "no CVE, changed manifest: no ::error::" "$out" 0
has "no CVE, changed manifest: skip notice" "$out" "#31"

FAKE_ALERTS="$FX/alerts-none.json" dep "dependabot_bad_range" 2 "nosuchref..$HEAD"
FAKE_ALERTS="" dep "dependabot_zero_pages" 2 "$HEAD..$DOCS"
has "zero pages: says so" "$out" "no page"

# A PR branched before the base branch changed package-lock.json: the PR itself changes only the README.
# The changed set is the merge base..head (three-dot), so master's own change is not the PR's fix.
G checkout -q -b pr "$BASE"
echo z > "$R/README.md"; G add -A; G commit -q -m "docs: pr"
PR=$(G rev-parse HEAD)
G checkout -q -
FAKE_ALERTS="$FX/alerts-high.json" dep "dependabot_pr_range_uses_merge_base" 1 "$HEAD..$PR"
has "merge base: the alert fails" "$out" "::error::Dependabot alert #14"
FAKE_ALERTS="$FX/alerts-high.json" dep "dependabot_three_dot_range_accepted" 1 "$HEAD...$PR"
: > "$T/summary"
FAKE_ALERTS="$FX/alerts-high.json" GITHUB_STEP_SUMMARY=$T/summary dep "dependabot_summary_run" 1 "$HEAD..$DOCS"
logs "dependabot summary: lists the alert" "$T/summary" "GHSA-rfgr-cjwv-66j6"
out=$(bash "$HERE/vuln-gate.sh" dependabot PlantechHubDev/example-service 2>&1); code=$?
if [ "$code" = 64 ]; then pass "dependabot usage: missing range"; else fail "dependabot usage: missing range" "exit $code: $out"; fi

exit $status
