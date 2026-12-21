#!/usr/bin/env bash
# Vulnerability-exception gate helpers.
# Usage:
#   vuln-gate.sh trivyignore-lint <file> [--today YYYY-MM-DD]
#       Fails (exit 1, one ::error:: line per bad entry) when an entry has no expiry or an expiry more
#       than 90 days after today. An already-expired entry is not a lint error: Trivy then reports the
#       finding again and the scan fails. Reads .trivyignore (`<ID> exp:YYYY-MM-DD [# comment]`) or
#       .trivyignore.yaml (`expired_at:` per entry).
#   vuln-gate.sh unexpired_ids <file> <today>
#       Prints the IDs whose expiry is after <today> (Trivy treats exp: as midnight UTC, so an entry
#       expires on its own day), one per line, for inspector below. A .trivyignore.yaml entry scoped by
#       paths: or purls: is left out: Trivy accepts it only there, so it never accepts a whole image.
#   vuln-gate.sh inspector <repository> <sha7> --digest sha256:<64 hex> [--ignorefile F] [--wait-seconds 900] [--poll-seconds 30]
#       The merge queue's Inspector gate on ECR image <repository>:sha-<sha7>. Reads the manifest
#       (aws ecr batch-get-image); for an image index, every linux/* child (attestation manifests
#       skipped), for a single-platform manifest the image itself. Polls each child's
#       describe-image-scan-findings (all nextToken pages) until its status is ACTIVE or COMPLETE;
#       IN_PROGRESS, PENDING or not scanned yet (ScanNotFoundException) are waited on until
#       --wait-seconds have passed (one deadline for all children). Findings with severity HIGH or
#       CRITICAL and status ACTIVE count, less those whose vulnerability ID an unexpired entry of the
#       ignore list names: --ignorefile, else the working directory's .trivyignore.yaml if present,
#       else its .trivyignore (the file dependency-scan.sh gives Trivy). One ::error:: per finding left.
#       --digest (required) is the image the caller outputs: sha-<sha7> MUST resolve to it
#       (describe-images), and that digest is what is read and scanned (batch-get-image imageDigest=).
#       Basic-scanning results (imageScanFindings.findings), or HIGH/CRITICAL findingSeverityCounts
#       with no enhanced finding returned, exit 2: the gate reads Inspector enhanced findings only.
#       Exit 0 pass, 1 findings, 2 not scanned, timed out, unsupported, tag/digest mismatch, or an
#       AWS or file error.
#   vuln-gate.sh dependabot <owner/repo> <range>
#       Open HIGH/CRITICAL Dependabot alerts of <owner/repo> (gh api --paginate; no page at all exits
#       2). <range> is <base>..<head> (or <base>...<head>); an alert whose dependency.manifest_path
#       `git diff --name-only <base>...<head>` (from the merge base) lists is skipped (its fix is in the
#       change); any other fails, one ::error:: each. Exit 0 pass, 1 alerts, 2 a gh or git error
#       (including the 403 of a repo with Dependabot alerts off: fail closed).
#       The changed-manifest skip trusts that the change's own fix is checked elsewhere before it
#       merges: for npm and pip manifests by the same job's Trivy fs scan (dependency-scan.sh over the
#       lockfiles), and for Gradle repos, whose alerts name build.gradle as manifest_path, by the
#       Gradle-lockfile dependency scan in java-service-ci.yml and java-library-ci.yml. An ecosystem
#       neither scan covers gets its alert skipped on a change that edits the manifest, unchecked.
# Both write a result table to $GITHUB_STEP_SUMMARY when it is set.
# Exit: 0 ok, 1 lint failure or findings, 2 gate could not decide, 64 usage.
set -uo pipefail

MAX_DAYS=90

# entries <file> <mode> <today>: python does the parsing and date math (no GNU/BSD date differences).
#   mode lint: ::error:: lines, exit 1 on any bad entry. mode ids: unexpired IDs.
entries() {
  python3 -I - "$1" "$2" "$3" "$MAX_DAYS" <<'PY'
import datetime, re, sys
path, mode, today, maxd = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
today = datetime.date.fromisoformat(today)
limit = today + datetime.timedelta(days=maxd)
try:
    lines = open(path, encoding="utf-8").read().splitlines()  # splitlines drops CRLF
except OSError as e:
    print(f"::error::cannot read {path}: {e}"); sys.exit(1)
entries = []  # (lineno, id, expiry-or-None)
if path.endswith((".yaml", ".yml")):
    # An entry is any list item at the section's list indent (nested lists such as paths are deeper).
    # Keys are read at the entry's key indent, so key order does not matter and nothing leaks across entries.
    cur, dash_indent, key_indent = None, None, None
    for n, raw in enumerate(lines, 1):
        s = raw.split(" #")[0].rstrip()
        if not s.strip() or s.lstrip().startswith("#"): continue
        indent = len(s) - len(s.lstrip())
        if indent == 0 and not re.match(r"-\s", s):  # a top-level key such as `vulnerabilities:`
            cur, dash_indent = None, None
            continue
        m = re.match(r"(\s*)-\s+(.*)$", s)
        if m and (dash_indent is None or indent == dash_indent):
            dash_indent = indent
            key_indent = len(s) - len(m.group(2))
            cur = [n, None, None, False]; entries.append(cur)
            s = " " * key_indent + m.group(2)   # the first key sits on the dash line
            indent = key_indent
        if cur is None or indent != key_indent: continue
        m = re.match(r"\s*id:\s*['\"]?([^'\"\s]+)", s)
        if m: cur[1] = m.group(1); continue
        m = re.match(r"\s*expired_at:\s*['\"]?(\d{4}-\d{2}-\d{2})", s)
        if m: cur[2] = m.group(1); continue
        # paths: or purls: scope the entry (Trivy accepts the finding only there): never image-wide.
        if re.match(r"\s*(paths|purls)\s*:", s): cur[3] = True
    # Fail closed: every `id` key in the file (any indent, block or inline form) must be an entry read above.
    id_keys = sum(len(re.findall(r"(?:^|[\s{,\-])id\s*:", l.split(" #")[0])) for l in lines if not l.lstrip().startswith("#"))
    if id_keys != sum(1 for e in entries if e[1] is not None):
        print(f"::error::{path}: could not account for every id entry; rewrite it in the plain block form")
        sys.exit(1)
else:
    for n, raw in enumerate(lines, 1):
        s = raw.strip()
        if not s or s.startswith("#"): continue
        s = s.split(" #")[0].split("\t#")[0].strip()
        parts = s.split()
        exp = None
        for p in parts[1:]:
            m = re.fullmatch(r"exp:(\d{4}-\d{2}-\d{2})", p)
            if m: exp = m.group(1)
        entries.append([n, parts[0], exp, False])
bad = 0
for n, eid, exp, scoped in entries:
    if eid is None:
        if mode == "lint":
            print(f"::error file={path},line={n}::entry has no readable id; cannot check its expiry"); bad += 1
        continue
    try:
        d = datetime.date.fromisoformat(exp) if exp else None
    except ValueError:
        d = None
    if mode == "lint":
        if d is None:
            print(f"::error file={path},line={n}::{eid} has no valid expiry (exp:YYYY-MM-DD / expired_at); exceptions MUST expire"); bad += 1
        elif d > limit:
            print(f"::error file={path},line={n}::{eid} expires {d}, more than {maxd} days after {today} (latest allowed {limit})"); bad += 1
    elif d is not None and d > today and not scoped:
        # Trivy reads exp: as midnight UTC, so an entry has expired on its own day.
        print(eid)
sys.exit(1 if bad else 0)
PY
}

unexpired_ids() { entries "$1" ids "$2"; }

today_utc() { date -u +%Y-%m-%d; }

WORK=""   # a temp dir, removed when the script exits (set in main)

summary() { if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }
is_uint() { [[ ${1:-} =~ ^[0-9]+$ ]]; }

# scan_page <repository> <digest> <token>: one describe-image-scan-findings page as JSON on stdout.
# Exit 0 ok, 3 not scanned yet (ScanNotFoundException), 2 any other error (printed).
scan_page() {
  local out err rc
  err=$(mktemp)
  out=$(aws ecr describe-image-scan-findings --repository-name "$1" --image-id "imageDigest=$2" \
    --no-paginate --max-results 1000 ${3:+--next-token "$3"} --output json 2>"$err"); rc=$?
  if [ "$rc" != 0 ]; then
    if grep -q ScanNotFoundException "$err"; then rm -f "$err"; return 3; fi
    echo "::error::describe-image-scan-findings $1@$2 failed: $(tr '\n' ' ' <"$err")"; rm -f "$err"; return 2
  fi
  rm -f "$err"
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$out" || { echo "::error::describe-image-scan-findings $1@$2: not JSON"; return 2; }
  printf '%s\n' "$out"
}

inspector() {
  local repo=${1:-} sha7=${2:-} digest='' ignorefile='' wait=900 poll=30 today
  shift 2 2>/dev/null || true
  while [ $# -gt 0 ]; do
    case $1 in
      --digest|--ignorefile|--wait-seconds|--poll-seconds)
        [ $# -ge 2 ] && [ -n "$2" ] || { echo "inspector: $1 needs a value" >&2; return 64; }
        case $1 in
          --digest) digest=$2 ;; --ignorefile) ignorefile=$2 ;;
          --wait-seconds) wait=$2 ;; --poll-seconds) poll=$2 ;;
        esac
        shift 2 ;;
      *) echo "inspector: unknown option $1" >&2; return 64 ;;
    esac
  done
  if ! [[ $repo =~ ^[a-z0-9][a-z0-9._/-]*$ ]] || ! [[ $sha7 =~ ^[0-9a-f]{7}$ ]] || ! [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] \
    || ! is_uint "$wait" || ! is_uint "$poll"; then
    echo "usage: vuln-gate.sh inspector <repository> <sha7> --digest sha256:<64 hex> [--ignorefile F] [--wait-seconds N] [--poll-seconds N]" >&2
    return 64
  fi
  local tag=sha-$sha7 work
  work=$WORK
  today=$(today_utc)

  # The acceptance list: unexpired IDs of the same exception file(s) Trivy reads.
  local files=() fl
  if [ -n "$ignorefile" ]; then
    [ -f "$ignorefile" ] || { echo "::error::ignore file $ignorefile does not exist"; return 2; }
    files=("$ignorefile")
  else
    # The file dependency-scan.sh gives Trivy: .trivyignore.yaml if present, else .trivyignore.
    if [ -f .trivyignore.yaml ]; then files=(.trivyignore.yaml); elif [ -f .trivyignore ]; then files=(.trivyignore); fi
  fi
  : > "$work/ignored"
  for fl in ${files[@]+"${files[@]}"}; do
    unexpired_ids "$fl" "$today" >> "$work/ignored" || { echo "::error::cannot read the exceptions in $fl"; return 2; }
  done

  # Scan exactly the image the job outputs: the tag must still name that digest.
  local tagged
  tagged=$(aws ecr describe-images --repository-name "$repo" --image-ids "imageTag=$tag" --output json 2>"$work/err") \
    || { echo "::error::describe-images $repo:$tag failed: $(tr '\n' ' ' <"$work/err")"; return 2; }
  tagged=$(jq -r '.imageDetails[0].imageDigest // "nothing"' <<<"$tagged" 2>/dev/null) || tagged="unreadable"
  if [ "$tagged" != "$digest" ]; then
    echo "::error::$repo:$tag is $tagged, not the job's digest $digest; refusing to gate a different image"
    return 2
  fi
  local img
  img=$(aws ecr batch-get-image --repository-name "$repo" --image-ids "imageDigest=$digest" \
    --accepted-media-types application/vnd.oci.image.index.v1+json application/vnd.docker.distribution.manifest.list.v2+json \
      application/vnd.oci.image.manifest.v1+json application/vnd.docker.distribution.manifest.v2+json \
    --output json 2>"$work/err") || { echo "::error::batch-get-image $repo:$tag failed: $(tr '\n' ' ' <"$work/err")"; return 2; }
  local children
  children=$(jq -r '
    if (.images | length) != 1 then error("no image: \(.failures // [] | map(.failureCode + " " + .failureReason) | join("; "))")
    elif .images[0].imageId.imageDigest != $want then error("batch-get-image returned \(.images[0].imageId.imageDigest)") else . end
    | .images[0] as $i | ($i.imageManifest | fromjson) as $m
    | if ($m.manifests | type) == "array" then
        $m.manifests[] | select((.annotations // {})["vnd.docker.reference.type"] != "attestation-manifest")
          | select((.platform.os // "") == "linux") | .digest
      else $i.imageId.imageDigest end' --arg want "$digest" <<<"$img" 2>"$work/err") \
    || { echo "::error::$repo:$tag: cannot read the manifest: $(tr '\n' ' ' <"$work/err")"; return 2; }
  [ -n "$children" ] || { echo "::error::$repo:$tag: the image index has no linux image"; return 2; }

  local deadline=$((SECONDS + wait)) d st page tok rc
  : > "$work/rows"
  for d in $children; do
    [[ $d =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "::error::$repo:$tag: bad child digest '$d'"; return 2; }
    while :; do
      page=$(scan_page "$repo" "$d" ""); rc=$?
      case $rc in
        0) st=$(jq -r '.imageScanStatus.status // "MISSING"' <<<"$page") ;;
        3) st=ScanNotFoundException ;;
        *) printf '%s\n' "$page"; return 2 ;;
      esac
      case $st in
        ACTIVE|COMPLETE) break ;;
        IN_PROGRESS|PENDING|ScanNotFoundException)
          if [ "$SECONDS" -ge "$deadline" ]; then
            echo "::error::$repo@$d: Inspector scan still $st after ${wait}s; the gate cannot pass an unscanned image"
            summary "Inspector: $repo:$tag NOT SCANNED ($st after ${wait}s)"
            return 2
          fi
          echo "$repo@$d: scan $st; waiting"
          sleep "$poll" ;;
        *)
          echo "::error::$repo@$d: Inspector scan status $st; the gate cannot pass an unscanned image"
          summary "Inspector: $repo:$tag NOT SCANNED ($st)"
          return 2 ;;
      esac
    done
    echo "$repo@$d: scan $st"
    local enhanced=0 basic=0 counted=0 counts=''
    while :; do
      # Fields joined by the unit separator (\x1f), never tabs: `read` collapses repeated
      # whitespace separators, so an empty field would shift the ones after it.
      jq -r '.imageScanFindings.enhancedFindings[]?
        | select((.severity == "HIGH" or .severity == "CRITICAL") and .status == "ACTIVE")
        | (.packageVulnerabilityDetails.vulnerabilityId // .title // .findingArn // "?") as $id | .severity as $s
        | (.packageVulnerabilityDetails.vulnerablePackages // [{}])[]
        | [$id, $s, (.name // "?"), (.version // "?"), (.fixedInVersion // "")] | map(tostring) | join("\u001f")' \
        <<<"$page" >> "$work/rows" || { echo "::error::$repo@$d: cannot read the findings"; return 2; }
      local nums e b c h
      nums=$(jq -r '.imageScanFindings as $f | [($f.enhancedFindings // [] | length), ($f.findings // [] | length),
        (($f.findingSeverityCounts // {}) | (.HIGH // 0), (.CRITICAL // 0))]
        | map(if type == "number" then tostring else "not-a-number" end) | join(" ")' <<<"$page" 2>"$work/err") \
        || { echo "::error::$repo@$d: cannot read the scan's counts: $(tr '\n' ' ' <"$work/err")"; return 2; }
      read -r e b c h <<<"$nums"
      if ! is_uint "$e" || ! is_uint "$b" || ! is_uint "$c" || ! is_uint "${h:-}"; then
        echo "::error::$repo@$d: finding counts are not whole numbers ($nums); the gate cannot decide"; return 2
      fi
      c=$((c + h))
      enhanced=$((enhanced + e)); basic=$((basic + b)); [ "$c" -le "$counted" ] || counted=$c
      [ -n "$counts" ] || counts=$(jq -c '.imageScanFindings.findingSeverityCounts // {}' <<<"$page")
      tok=$(jq -r '.nextToken // ""' <<<"$page")
      [ -n "$tok" ] || break
      page=$(scan_page "$repo" "$d" "$tok") || { printf '%s\n' "$page"; return 2; }
    done
    # Basic scanning reports COMPLETE with results in .findings, which this gate does not read; and
    # HIGH/CRITICAL counts that no enhanced finding accounts for mean results it cannot see. Fail closed.
    if [ "$basic" -gt 0 ]; then
      echo "::error::$repo@$d: $basic basic scanning findings (imageScanFindings.findings); this gate reads Inspector enhanced findings only, so it cannot decide. Turn on enhanced scanning for $repo"
      summary "Inspector: $repo:$tag CANNOT DECIDE (basic scanning results)"
      return 2
    fi
    if [ "$enhanced" = 0 ] && [ "$counted" -gt 0 ]; then
      echo "::error::$repo@$d: findingSeverityCounts $counts report HIGH/CRITICAL findings but no enhanced finding was returned; the gate cannot decide"
      summary "Inspector: $repo:$tag CANNOT DECIDE (severity counts without findings)"
      return 2
    fi
  done

  local id sev pkg ver fixed bad=0
  summary "### Inspector: $repo:$tag" "" "| Finding | Severity | Package | Version | Fixed in | Result |" "|---|---|---|---|---|---|"
  while IFS=$'\x1f' read -r id sev pkg ver fixed; do
    if grep -qxF -- "$id" "$work/ignored"; then
      echo "::notice::$id ($sev) in $pkg $ver: accepted by an unexpired exception"
      summary "| $id | $sev | $pkg | $ver | ${fixed:--} | accepted (exception) |"
    else
      echo "::error::$id ($sev) in $pkg $ver: ${fixed:+fixed in $fixed}${fixed:-no fixed version} (image $repo:$tag)"
      summary "| $id | $sev | $pkg | $ver | ${fixed:--} | **fails** |"
      bad=1
    fi
  done < <(sort -u "$work/rows")
  if [ "$bad" = 1 ]; then
    summary "" "Fix the dependency, or add an approved expiring entry to .trivyignore."
    return 1
  fi
  [ -s "$work/rows" ] || summary "| none | | | | | pass |"
  echo "Inspector: no unexcepted HIGH/CRITICAL finding in $repo:$tag"
}

dependabot() {
  local repo=${1:-} range=${2:-}
  if ! [[ $repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || [ -z "$range" ]; then
    echo "usage: vuln-gate.sh dependabot <owner/repo> <range>" >&2; return 64
  fi
  local work changed raw rows
  work=$WORK
  # Three-dot: the changes since the merge base, so a manifest the base branch changed after the
  # PR branched is not counted as the PR's own fix (on merge_group the base is the merge base anyway).
  local diffrange=$range
  [[ $range == *...* ]] || diffrange=${range/../...}
  changed=$(git diff --name-only "$diffrange" -- 2>"$work/err") \
    || { echo "::error::git diff $range failed: $(tr '\n' ' ' <"$work/err")"; return 2; }
  raw=$(gh api --paginate "repos/$repo/dependabot/alerts?state=open&severity=high,critical&per_page=100" 2>"$work/err") \
    || { echo "::error::cannot list Dependabot alerts of $repo (failing closed): $(tr '\n' ' ' <"$work/err")"; return 2; }
  # --paginate prints one JSON array per page; -s joins them.
  rows=$(jq -rs 'if length == 0 then error("gh returned no page")
    elif all(.[]; type == "array") then add else error("not a list of alerts") end | .[]
    | select(.state == "open" and ((.security_advisory.severity // "") | ascii_downcase | . == "high" or . == "critical"))
    | [(.number | tostring), (.security_advisory.ghsa_id // "?"), (.security_advisory.cve_id // ""),
       (.security_advisory.severity | ascii_upcase), (.dependency.package.ecosystem // "?"),
       (.dependency.package.name // "?"), (.dependency.manifest_path // "")] | map(tostring) | join("\u001f")' <<<"$raw" 2>"$work/err") \
    || { echo "::error::cannot read the Dependabot alerts of $repo: $(tr '\n' ' ' <"$work/err")"; return 2; }
  local n ghsa cve sev eco pkg mf bad=0 ids
  summary "### Dependabot: $repo" "" "| Alert | Advisory | Severity | Package | Manifest | Result |" "|---|---|---|---|---|---|"
  # \x1f-separated (see inspector): a GHSA-only advisory has an empty CVE field.
  while IFS=$'\x1f' read -r n ghsa cve sev eco pkg mf; do
    [ -n "$n" ] || continue
    ids=$ghsa${cve:+/$cve}
    if [ -n "$mf" ] && grep -qxF -- "$mf" <<<"$changed"; then
      echo "::notice::Dependabot alert #$n $ids ($sev) in $eco $pkg ($mf): this change edits $mf, so its fix is in flight"
      summary "| #$n | $ids | $sev | $pkg | $mf | skipped (manifest changed) |"
    else
      echo "::error::Dependabot alert #$n $ids ($sev) in $eco $pkg ($mf) is open: fix it or dismiss it with a recorded reason"
      summary "| #$n | $ids | $sev | $pkg | $mf | **fails** |"
      bad=1
    fi
  done <<<"$rows"
  [ -n "$rows" ] || summary "| none | | | | | pass |"
  [ "$bad" = 0 ] || return 1
  echo "Dependabot: no open HIGH/CRITICAL alert outside this change's manifests"
}

main() {
  WORK=$(mktemp -d) || return 2
  trap 'rm -rf "$WORK"' EXIT
  case "${1:-}" in
    trivyignore-lint)
      local file=${2:-} today
      [ -n "$file" ] || { echo "usage: vuln-gate.sh trivyignore-lint <file> [--today YYYY-MM-DD]" >&2; return 64; }
      today=$(today_utc)
      if [ "${3:-}" = "--today" ]; then today=${4:-}; elif [ -n "${3:-}" ]; then return 64; fi
      [ -n "$today" ] || return 64
      entries "$file" lint "$today" ;;
    unexpired_ids)
      [ -n "${2:-}" ] && [ -n "${3:-}" ] || { echo "usage: vuln-gate.sh unexpired_ids <file> <today>" >&2; return 64; }
      unexpired_ids "$2" "$3" ;;
    inspector) shift; inspector "$@" ;;
    dependabot) shift; dependabot "$@" ;;
    *) echo "usage: vuln-gate.sh trivyignore-lint|unexpired_ids|inspector|dependabot ..." >&2; return 64 ;;
  esac
}

# Sourced by later subcommands' tests: only run main when executed.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
