#!/usr/bin/env bash
# Vulnerability-exception gate helpers.
# Usage:
#   vuln-gate.sh trivyignore-lint <file> [--today YYYY-MM-DD]
#       Fails (exit 1, one ::error:: line per bad entry) when an entry has no expiry or an expiry more
#       than 90 days after today. An already-expired entry is not a lint error: Trivy then reports the
#       finding again and the scan fails. Reads .trivyignore (`<ID> exp:YYYY-MM-DD [# comment]`) or
#       .trivyignore.yaml (`expired_at:` per entry).
#   vuln-gate.sh unexpired_ids <file> <today>
#       Prints the IDs whose expiry is on or after <today>, one per line (reused by later subcommands).
# Exit: 0 ok, 1 lint failure, 64 usage.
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
    cur = None
    for n, raw in enumerate(lines, 1):
        s = raw.split(" #")[0].strip()
        m = re.match(r"-\s+id:\s*['\"]?([^'\"\s]+)", s)
        if m:
            cur = [n, m.group(1), None]; entries.append(cur); continue
        m = re.match(r"expired_at:\s*['\"]?(\d{4}-\d{2}-\d{2})", s)
        if m and cur: cur[2] = m.group(1)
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
        entries.append([n, parts[0], exp])
bad = 0
for n, eid, exp in entries:
    try:
        d = datetime.date.fromisoformat(exp) if exp else None
    except ValueError:
        d = None
    if mode == "lint":
        if d is None:
            print(f"::error file={path},line={n}::{eid} has no valid expiry (exp:YYYY-MM-DD / expired_at); exceptions MUST expire"); bad += 1
        elif d > limit:
            print(f"::error file={path},line={n}::{eid} expires {d}, more than {maxd} days after {today} (latest allowed {limit})"); bad += 1
    elif d is not None and d >= today:
        print(eid)
sys.exit(1 if bad else 0)
PY
}

unexpired_ids() { entries "$1" ids "$2"; }

today_utc() { date -u +%Y-%m-%d; }

main() {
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
    *) echo "usage: vuln-gate.sh trivyignore-lint|unexpired_ids ..." >&2; return 64 ;;
  esac
}

# Sourced by later subcommands' tests: only run main when executed.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
