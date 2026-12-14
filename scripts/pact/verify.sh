#!/usr/bin/env bash
# Usage: verify.sh <provider> <pacts-root> <reports-dir>
# Env: TEST_FILTER (required, Gradle --tests pattern of the active verification test), PENDING_TEST_FILTER (optional;
#      empty skips the pending pacts), GRADLEW (default ./gradlew).
# Verifies the consumer contracts fetched by `oci-pull.sh --pr-tags` (<pacts-root>/<source>/<package>/*.json, source
# `default` or `pr-<n>`) against the provider, and leaves one report folder per source, <reports-dir>/<source>/, holding
# <provider>.json, <provider>.pending.json and summary.txt: the layout results.sh and show-summary.sh read.
#
# One run (the normal path): Gradle runs the active test once with PACT_FOLDER=<pacts-root>, so one test JVM, one Spring
# context and one database container verify every source (the providers' ConsumerPactsLoader walks the whole tree), and
# the pending test likewise once. The combined pact-jvm reports, in <reports-dir>/../pact-all/{active,pending}/, are split
# per source by each entry's consumer.source.file (pact-jvm records the pact file it verified). The run's summary.txt
# must count, per consumer, at least the active pacts fetched for this provider across all sources. Each source then
# gets its own summary lines (`::notice::verified <k> active pacts from <consumer> under <pacts-root>/<source>`), where
# <k> is measured from the split report: the distinct pact files of that source and consumer the report has entries
# for, plus fetched pacts with no interactions (nothing to verify, so no entry). A notice line says so.
#
# Fallback: it prints a ::warning:: and verifies each source in its own Gradle run, as before issue 60, when
# - that summary is missing or short (an active pact the loader cannot read anywhere in the tree fails the whole run
#   before any report, or a provider whose loader does not walk subfolders), or
# - the run reported entries, but some source and consumer has fewer reported pact files than were fetched (pact-jvm
#   attributed entries to another source's file). With no entry at all (the Spring context failed) it does not fall
#   back: every source would fail the same way, one slow run at a time; every interaction is recorded failed instead.
# One bad pr-<n> contract then cannot fail the default ones.
#
# Exit 1 when the default contracts do not verify: show-summary.sh fails for `default`, or (one run) an active default
# interaction is not passed in results.sh's reading, or the run failed with no failed interaction anywhere (a build
# failure, fail-closed); (per source) the default run failed. A pr-<n> source that does not verify only prints a notice.
# Exit 2 on a usage error. Nothing fetched: a notice, no Gradle run, exit 0.
set -uo pipefail
[ $# -eq 3 ] || { echo "usage: verify.sh <provider> <pacts-root> <reports-dir>" >&2; exit 2; }
provider=$1 root=${2%/} reports=${3%/}
[[ $provider =~ ^[a-z0-9][a-z0-9._-]*$ ]] || { echo "::error::Invalid provider name '$provider'"; exit 2; }
[ -n "${TEST_FILTER:-}" ] || { echo "::error::TEST_FILTER is empty"; exit 2; }
pending_filter=${PENDING_TEST_FILTER:-}
gradlew=${GRADLEW:-./gradlew}
here=$(cd "$(dirname "$0")" && pwd)
work=$(dirname "$reports")
all="$work/pact-all"
shopt -s nullglob

sources=()
for d in "$root"/*/; do
  s=$(basename "$d")
  if [ "$s" = default ] || [[ $s =~ ^pr-[0-9]+$ ]]; then sources+=("$s"); fi
done
if [ ${#sources[@]} -eq 0 ]; then
  echo "::notice::no consumer contracts were fetched under $root; nothing to verify"
  exit 0
fi

# fetched_active: one "<source>\t<consumer>\t<interactions>" line per fetched active pact file of this provider (any
# depth); <interactions> is the pact's interaction count.
fetched_active() {
  local s f
  for s in "${sources[@]}"; do
    while IFS= read -r -d '' f; do
      jq -r --arg p "$provider" --arg s "$s" 'select(type == "object" and (.interactions | type) == "array"
          and .provider.name == $p and (.consumer.name | type) == "string" and (.consumer.name | endswith(".pending") | not))
        | "\($s)\t\(.consumer.name | gsub("[\t\n\r]"; " "))\t\(.interactions | length)"' "$f" 2>/dev/null || true
    done < <(find "$root/$s" -type f -name '*.json' -print0)
  done
}

# per_source: the pre-issue-60 path, one Gradle run per source (and one more per source for the pending pacts).
per_source() {
  local rc=0 dir source rep run pending_report
  rm -rf "${reports:?}" "${work:?}/pact-pending"
  for source in "${sources[@]}"; do
    dir="$root/$source/"
    rep="$reports/$source"
    echo "::group::Verify $source contracts"
    run=0
    PACT_FOLDER="$dir" PACT_REPORT_DIR="$rep" "$gradlew" cleanTest test --tests "$TEST_FILTER" || run=$?
    echo "::endgroup::"
    bash "$here/show-summary.sh" "$rep" "$dir" "$provider" || run=1
    # Pending pacts (<consumer>.pending) verify in their own run and report folder, because pact-jvm names the
    # report <provider>.json; the copy lands where results.sh reads it. A pending mismatch never fails the run.
    if [ -n "$pending_filter" ]; then
      echo "::group::Verify $source pending contracts"
      PACT_FOLDER="$dir" PACT_REPORT_DIR="$work/pact-pending/$source" "$gradlew" cleanTest test --tests "$pending_filter" \
        || echo "::notice::the pending verification run for $source failed; its interactions are recorded as failed"
      echo "::endgroup::"
      grep -h '^::warning::' "$work/pact-pending/$source/pending-warnings.txt" 2>/dev/null || true
      pending_report="$work/pact-pending/$source/$provider.json"
      if [ -f "$pending_report" ]; then mkdir -p "$rep"; cp "$pending_report" "$rep/$provider.pending.json"; fi
    fi
    if [ "$run" -ne 0 ]; then
      if [ "$source" = default ]; then
        echo "::error::The default contracts do not verify"
        rc=1
      else
        echo "::notice::$source contracts do not verify (recorded as failed in the results; this does not fail the run)"
      fi
    fi
  done
  return "$rc"
}

# split <combined-report-dir> <file-name>: <reports-dir>/<source>/<file-name> per source, holding the execution entries
# whose pact file lies under <pacts-root>/<source>/. Entries from no source folder are dropped with a warning (their
# interactions then count as failed in results.sh).
split() {
  local from=$1 name=$2 files s n
  files=("$from"/*.json)
  [ ${#files[@]} -gt 0 ] || return 0
  for s in "${sources[@]}"; do
    n=$(jq -s --arg f "$root/$s/" '[.[] | (.execution // [])[] | select((.consumer.source.file // "") | startswith($f))] | length' "${files[@]}")
    [ "$n" -gt 0 ] || continue
    mkdir -p "$reports/$s"
    jq -s --arg f "$root/$s/" '(.[0] | del(.execution)) + {execution: [.[] | (.execution // [])[]
      | select((.consumer.source.file // "") | startswith($f))]}' "${files[@]}" > "$reports/$s/$name"
  done
  n=$(jq -s --arg r "$root/" '[.[] | (.execution // [])[] | select((.consumer.source.file // "") as $p
      | ($p | startswith($r)) and (($p | ltrimstr($r) | split("/")[0]) | test("^(default|pr-[0-9]+)$")) | not)] | length' "${files[@]}")
  [ "$n" -eq 0 ] || echo "::warning::$n verification report entries name no pact file under $root/<source>/; their interactions are recorded as failed"
}

one_run() {
  local run=0 fetched counts verified short s rc=0 failing src_fail res entries attributed reported counted rfiles
  rm -rf "${reports:?}" "${all:?}"
  echo "::group::Verify the contracts of every source (${#sources[@]}) in one run"
  PACT_FOLDER="$root" PACT_REPORT_DIR="$all/active" "$gradlew" cleanTest test --tests "$TEST_FILTER" || run=$?
  echo "::endgroup::"

  # Did the run load every fetched active pact? Per consumer: verified (summary lines under <pacts-root>) >= fetched.
  fetched=$(fetched_active)
  [ -f "$all/active/summary.txt" ] || return 3
  verified=$(sed -nE 's/^::notice::verified ([0-9]{1,6}) active pacts from ([^ ]+) under (.+)$/\1\t\2\t\3/p' "$all/active/summary.txt" \
    | awk -F'\t' -v r="$root" '{ f = $3; sub(/\/+$/, "", f); if (f == r) print $1 "\t" $2 }')
  counts=$(printf '%s\n' "$fetched" | awk -F'\t' 'NF == 3 { c[$2]++ } END { for (k in c) print c[k] "\t" k }')
  short=$(awk -F'\t' 'NR == FNR { v[$2] += $1; next } NF == 2 && (v[$2] + 0) < ($1 + 0) { print $2 }' \
    <(printf '%s\n' "$verified") <(printf '%s\n' "$counts"))
  [ -z "$short" ] || return 3

  if [ -n "$pending_filter" ]; then
    echo "::group::Verify the pending contracts of every source in one run"
    PACT_FOLDER="$root" PACT_REPORT_DIR="$all/pending" "$gradlew" cleanTest test --tests "$pending_filter" \
      || echo "::notice::the pending verification run failed; the pending interactions it did not report are recorded as failed"
    echo "::endgroup::"
    grep -h '^::warning::' "$all/pending/pending-warnings.txt" 2>/dev/null || true
  fi

  split "$all/active" "$provider.json"
  split "$all/pending" "$provider.pending.json"
  # Per source and consumer: pact files the split report has entries for, plus fetched pacts with no interactions.
  entries=0
  rfiles=("$all/active"/*.json)
  [ ${#rfiles[@]} -eq 0 ] || entries=$(jq -s '[.[] | (.execution // [])[]] | length' "${rfiles[@]}" 2>/dev/null || echo 0)
  attributed=""
  for s in "${sources[@]}"; do
    mkdir -p "$reports/$s"
    reported=""
    [ ! -f "$reports/$s/$provider.json" ] || reported=$(jq -r '[.execution[] | [(.consumer.name // "" | gsub("[\t\n\r]"; " ")), (.consumer.source.file // "")]]
      | unique[] | "\(.[0])"' "$reports/$s/$provider.json")
    counted=$( { printf '%s\n' "$reported"; printf '%s\n' "$fetched" | awk -F'\t' -v s="$s" '$1 == s && $3 == 0 { print $2 }'; } \
      | awk 'NF { c[$0]++ } END { for (k in c) print c[k] "\t" k }')
    {
      echo "::notice::$s: active pact counts below are split from the one-run report (pact files it has entries for under $root/$s, plus fetched pacts with no interactions)"
      printf '%s\n' "$counted" | while IFS=$'\t' read -r k c; do
        [ -n "$c" ] && echo "::notice::verified $k active pacts from $c under $root/$s"
      done
    } > "$reports/$s/summary.txt"
    short=$(awk -F'\t' 'NR == FNR { v[$2] = $1; next } NF == 2 && (v[$2] + 0) < ($1 + 0) { print $2 }' \
      <(printf '%s\n' "$counted") \
      <(printf '%s\n' "$fetched" | awk -F'\t' -v s="$s" '$1 == s { c[$2]++ } END { for (k in c) print c[k] "\t" k }'))
    [ -z "$short" ] || attributed="$attributed $s"
  done
  if [ -n "$attributed" ] && [ "$entries" -gt 0 ]; then
    echo "::notice::reported pact files short for:$attributed"
    return 4
  fi

  # Which sources hold an active interaction that is not passed (results.sh's reading, so one missing from the
  # reports counts too)?
  res=$(bash "$here/results.sh" "$provider" "$root" "$reports" verify 2>/dev/null) || res='{"interactions":[]}'
  failing=$(jq -r '[.interactions[] | select((.consumer | endswith(".pending") | not) and .status != "passed") | .source] | unique[]' <<<"$res")
  if [ "$run" -ne 0 ] && [ -z "$failing" ]; then
    echo "::error::The verification run failed (exit $run) but no interaction failed; the default contracts are treated as not verified"
    rc=1
  fi
  for s in "${sources[@]}"; do
    src_fail=0
    bash "$here/show-summary.sh" "$reports/$s" "$root/$s/" "$provider" || src_fail=1
    grep -qxF -- "$s" <<<"$failing" && src_fail=1
    [ "$src_fail" -eq 1 ] || continue
    if [ "$s" = default ]; then
      echo "::error::The default contracts do not verify"
      rc=1
    else
      echo "::notice::$s contracts do not verify (recorded as failed in the results; this does not fail the run)"
    fi
  done
  return "$rc"
}

rc=0
one_run || rc=$?
if [ "$rc" -eq 3 ] || [ "$rc" -eq 4 ]; then
  if [ "$rc" -eq 3 ]; then
    echo "::warning::One verification run over every source did not load every fetched contract (see the run above); verifying each source in its own run instead"
  else
    echo "::warning::One verification run over every source did not report every fetched contract under its own source; verifying each source in its own run instead"
  fi
  rc=0
  per_source || rc=$?
fi
exit "$rc"
