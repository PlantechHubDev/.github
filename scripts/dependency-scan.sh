#!/usr/bin/env bash
# Scans a directory for HIGH/CRITICAL findings with Trivy (lockfile vulnerabilities and Terraform
# misconfigurations), run as a Docker image with the directory mounted read-only.
# Usage: dependency-scan.sh <dir>
# Exit: 0 clean (or nothing to scan), 1 findings, 2 tool error (Docker missing, Trivy crash, bad output).
# Env: TRIVY_IMAGE overrides the pinned image (tests and CI use the same pin);
#      TRIVY_CACHE_DIR is a host directory for Trivy's DB cache (default ~/.cache/pth-trivy).
#      DEPENDENCY_SCAN_SKIP_DIRS adds comma-separated directories (relative to <dir>) to the skipped set.
# Exceptions: .trivyignore.yaml if present, else .trivyignore, in <dir>; entries expire (see vuln-gate.sh).
set -uo pipefail

IMAGE=${TRIVY_IMAGE:-aquasec/trivy:0.74.0}
DIR=${1:-}
[ -n "$DIR" ] && [ -d "$DIR" ] || { echo "::error::usage: dependency-scan.sh <dir>" >&2; exit 2; }
DIR=$(cd "$DIR" && pwd)
command -v docker >/dev/null 2>&1 || { echo "::error::docker is not available; dependency-scan cannot run" >&2; exit 2; }

CACHE=${TRIVY_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/pth-trivy}
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
mkdir -p "$CACHE" 2>/dev/null || CACHE=$OUT/cache

SKIP=.worktrees,node_modules,.terraform,.pth-checks
[ -z "${DEPENDENCY_SCAN_SKIP_DIRS:-}" ] || SKIP=$SKIP,$DEPENDENCY_SCAN_SKIP_DIRS

ignore=()
if [ -f "$DIR/.trivyignore.yaml" ]; then ignore=(--ignorefile /repo/.trivyignore.yaml)
elif [ -f "$DIR/.trivyignore" ]; then ignore=(--ignorefile /repo/.trivyignore); fi

docker run --rm -v "$DIR:/repo:ro" -v "$OUT:/out" -v "$CACHE:/root/.cache/trivy" "$IMAGE" \
  fs --scanners vuln,misconfig --misconfig-scanners terraform --include-dev-deps \
  --severity HIGH,CRITICAL --exit-code 1 --no-progress --quiet --skip-version-check \
  --skip-dirs "$SKIP" \
  ${ignore[@]+"${ignore[@]}"} --format json --output /out/report.json /repo
code=$?

if [ "$code" != 0 ] && [ "$code" != 1 ]; then
  echo "::error::trivy did not run cleanly (exit $code)" >&2; exit 2
fi
[ -s "$OUT/report.json" ] || { echo "::error::trivy wrote no report (exit $code)" >&2; exit 2; }

# Render the report; python exits 10 when there are findings, 0 clean, 11 empty (nothing scanned), else tool error.
python3 -I - "$OUT/report.json" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception as e:
    print(f"::error::cannot read trivy report: {e}", file=sys.stderr); sys.exit(2)
results = data.get("Results") or []
found = 0
for r in results:
    target = r.get("Target", "?")
    for v in r.get("Vulnerabilities") or []:
        found += 1
        print(f"::error::{v.get('VulnerabilityID')} {v.get('Severity')} {v.get('PkgName')} {v.get('InstalledVersion')} "
              f"(fixed: {v.get('FixedVersion') or 'none'}) in {target}")
    for m in r.get("Misconfigurations") or []:
        found += 1
        print(f"::error::{m.get('ID')} {m.get('Severity')} {m.get('Title')} in {target}")
if found:
    sys.exit(10)
if not results:
    print("nothing to scan: no lockfiles or Terraform files found"); sys.exit(11)
print(f"clean: {len(results)} target(s) scanned, no HIGH/CRITICAL findings")
PY
rc=$?
case $rc in
  10) [ "$code" = 1 ] || { echo "::error::report has findings but trivy exited $code" >&2; exit 2; }; exit 1 ;;
  0|11) [ "$code" = 0 ] || { echo "::error::trivy exited 1 with no findings in its report" >&2; exit 2; }; exit 0 ;;
  *) exit 2 ;;
esac
