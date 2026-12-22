#!/usr/bin/env bash
# Tests dependency-scan.sh (Trivy in Docker) and vuln-gate.sh trivyignore-lint on fixture repos.
# Needs Docker and network (Trivy DB download on first run). Runs one Trivy container at a time.
# Usage: bash scripts/test-dependency-scan.sh   (exit 0 when every case passes)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
FX=$HERE/fixtures/dependency-scan
export TRIVY_IMAGE=${TRIVY_IMAGE:-aquasec/trivy:0.74.0}
status=0
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

pass() { echo "PASS $1"; }
fail() { echo "FAIL $1: $2"; status=1; }

# scan <name> <want-exit> <want-output-substring> <dir>
scan() {
  local name=$1 want=$2 sub=$3 dir=$4 out code
  out=$(bash "$HERE/dependency-scan.sh" "$dir" 2>&1); code=$?
  if [ "$code" != "$want" ]; then fail "$name" "exit $code want $want: $out"
  elif [ -n "$sub" ] && ! grep -q -- "$sub" <<<"$out"; then fail "$name" "output lacks '$sub': $out"
  else pass "$name"; fi
}
# lint <name> <want-exit> <file>
lint() {
  local name=$1 want=$2 file=$3 out code
  out=$(bash "$HERE/vuln-gate.sh" trivyignore-lint "$file" --today 2026-12-21 2>&1); code=$?
  if [ "$code" != "$want" ]; then fail "$name" "exit $code want $want: $out"
  elif [ "$want" = 1 ] && ! grep -q '^::error' <<<"$out"; then fail "$name" "no ::error line: $out"
  else pass "$name"; fi
}
# fixture <name>: copy a fixture into a temp dir under the real file names (committed as *.fixture so the
# repo's own scan does not parse them); prints the directory.
fixture() {
  local d=$TMP/fx-$1 f
  mkdir -p "$d"
  for f in "$FX/$1/"*; do cp "$f" "$d/$(basename "${f%.fixture}")"; done
  echo "$d"
}
# wait for free memory >= 30% before starting Trivy (laptop guard; skipped where memory_pressure is absent)
mem_wait() {
  command -v memory_pressure >/dev/null || return 0
  local free tries=0
  while :; do
    free=$(memory_pressure | tail -1 | grep -o '[0-9]*%' | tr -d %)
    [ "${free:-100}" -ge 30 ] && return 0
    tries=$((tries + 1)); [ "$tries" -gt 60 ] && return 0
    sleep 10
  done
}

# --- lint (no Docker)
# lint cases use --today 2026-12-21: 90 days out is 2027-03-21
printf '# why\nCVE-2025-11111\n' > "$TMP/noexp"
lint "lint: entry without exp: fails" 1 "$TMP/noexp"
printf 'CVE-2025-11111 exp:2027-03-22\n' > "$TMP/far"   # today+91
lint "lint: exp: 91 days out fails" 1 "$TMP/far"
printf 'CVE-2025-11111 exp:2027-03-21\n' > "$TMP/edge"  # today+90
lint "lint: exp: 90 days out passes" 0 "$TMP/edge"
printf '# comment\r\nCVE-2025-11111 exp:2027-01-20 # patched upstream soon\r\nGHSA-abcd-efgh-ijkl exp:2027-01-20\r\n' > "$TMP/lint_trailing_comment_crlf"
lint "lint_trailing_comment_crlf" 0 "$TMP/lint_trailing_comment_crlf"
printf 'CVE-2025-11111 exp:2020-01-01\n' > "$TMP/expired-lint"
lint "lint: already-expired entry is not a lint error" 0 "$TMP/expired-lint"
cat > "$TMP/ok.yaml" <<'YAML'
vulnerabilities:
  - id: CVE-2025-11111
    statement: waiting on upstream
    expired_at: 2027-01-20
YAML
lint "lint yaml: expired_at within 90 days passes" 0 "$TMP/ok.yaml"
sed 's/2027-01-20/2027-06-01/' "$TMP/ok.yaml" > "$TMP/far.yaml"
lint "lint yaml: expired_at over 90 days fails" 1 "$TMP/far.yaml"
sed '/expired_at/d' "$TMP/ok.yaml" > "$TMP/noexp.yaml"
lint "lint yaml: missing expired_at fails" 1 "$TMP/noexp.yaml"
cat > "$TMP/reorder.yaml" <<'YAML'
misconfigurations:
  - statement: by design
    id: AVD-AWS-0095
    paths:
      - "main.tf"
YAML
lint "lint yaml: id not first key, no expired_at, fails" 1 "$TMP/reorder.yaml"
cat > "$TMP/reorder2.yaml" <<'YAML'
vulnerabilities:
  - id: CVE-2025-11111
    expired_at: 2027-01-20
  - statement: no id and a stray date
    expired_at: 2027-01-20
YAML
lint "lint yaml: entry without readable id fails" 1 "$TMP/reorder2.yaml"
cat > "$TMP/reorder3.yaml" <<'YAML'
vulnerabilities:
  - id: CVE-2025-11111
    statement: first
    paths:
      - "a"
  - statement: second
    expired_at: 2027-01-20
    id: CVE-2025-22222
YAML
lint "lint yaml: expired_at after id of the previous entry does not leak" 1 "$TMP/reorder3.yaml"
cat > "$TMP/reorder4.yaml" <<'YAML'
vulnerabilities:
  - statement: ok
    id: CVE-2025-22222
    expired_at: 2027-01-20
    paths:
      - "a"
YAML
lint "lint yaml: reordered keys with expiry pass" 0 "$TMP/reorder4.yaml"
printf 'vulnerabilities:\n- id: CVE-2025-11111\n  statement: x\n' > "$TMP/c0a.yaml"
lint "lint yaml: column-0 list, id first, no expiry fails" 1 "$TMP/c0a.yaml"
printf 'vulnerabilities:\n- statement: x\n  id: CVE-2025-11111\n' > "$TMP/c0b.yaml"
lint "lint yaml: column-0 list, statement first, no expiry fails" 1 "$TMP/c0b.yaml"
printf 'vulnerabilities:\n- statement: x\n  id: CVE-2025-11111\n  expired_at: 2027-01-20\n' > "$TMP/c0c.yaml"
lint "lint yaml: column-0 list with expiry passes" 0 "$TMP/c0c.yaml"
printf 'vulnerabilities:\n  - {id: CVE-2025-11111, statement: x}\n' > "$TMP/inline.yaml"
lint "lint yaml: inline map the parser cannot read fails via cross-check" 1 "$TMP/inline.yaml"
out=$(bash "$HERE/vuln-gate.sh" unexpired_ids "$TMP/lint_trailing_comment_crlf" 2026-12-21 2>&1 | tr '\n' ' ')
if [ "$out" = "CVE-2025-11111 GHSA-abcd-efgh-ijkl " ]; then pass "unexpired_ids lists IDs"; else fail "unexpired_ids lists IDs" "got '$out'"; fi
out=$(bash "$HERE/vuln-gate.sh" unexpired_ids "$TMP/expired-lint" 2026-12-21 2>&1)
if [ -z "$out" ]; then pass "unexpired_ids skips expired"; else fail "unexpired_ids skips expired" "got '$out'"; fi

# --- scans (Docker)
mem_wait; scan "npm-vuln fails naming cross-spawn" 1 "cross-spawn" "$(fixture npm-vuln)"
mem_wait; scan "pip-vuln fails naming PyJWT" 1 "PyJWT" "$(fixture pip-vuln)"
mem_wait; scan "tf-misconfig fails naming AWS-0095" 1 "AWS-0095" "$(fixture tf-misconfig)"
mem_wait; scan "gradle-vuln fails naming spring-webmvc" 1 "spring-webmvc" "$(fixture gradle-vuln)"
mem_wait; scan "gradle-clean passes" 0 "" "$(fixture gradle-clean)"
mem_wait; scan "npm-clean passes" 0 "" "$(fixture npm-clean)"
scan "empty passes with nothing to scan" 0 "nothing to scan" "$(fixture empty)"

# ignored / expired: npm-vuln plus a .trivyignore generated now, listing every CVE Trivy reports
mem_wait
mkdir "$TMP/ids"; cp "$(fixture npm-vuln)/"* "$TMP/ids/"
IDS=$(docker run --rm -v "$TMP/ids:/repo:ro" "$TRIVY_IMAGE" fs --scanners vuln --include-dev-deps \
  --severity HIGH,CRITICAL --format json --quiet /repo 2>/dev/null \
  | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print("\n".join(sorted({v["VulnerabilityID"] for r in d.get("Results",[]) for v in r.get("Vulnerabilities") or []})))')
if [ -z "$IDS" ]; then fail "ignored/expired setup" "no ids from trivy for npm-vuln"; else
  for kind in ignored expired; do
    mkdir "$TMP/$kind"; cp "$(fixture npm-vuln)/"* "$TMP/$kind/"
    if [ "$kind" = ignored ]; then exp=$(python3 -I -c 'import datetime as d; print(d.date.today()+d.timedelta(30))')
    else exp=$(python3 -I -c 'import datetime as d; print(d.date.today()-d.timedelta(1))'); fi
    while read -r id; do echo "$id exp:$exp"; done <<<"$IDS" > "$TMP/$kind/.trivyignore"
  done
  mem_wait; scan "ignored (exp today+30) passes" 0 "" "$TMP/ignored"
  mem_wait; scan "expired (exp today-1) fails" 1 "cross-spawn" "$TMP/expired"
fi
exit $status
