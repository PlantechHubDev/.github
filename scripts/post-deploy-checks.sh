#!/usr/bin/env bash
# post-deploy-checks.sh <cluster> <service> <sha256:digest> <since-iso> <log-group> <alarm-prefix> [<alarm-prefix-2>]
#
# Read-only checks that a deployment of an ECS service is healthy (pth-context platform-ops
# decision 0124). Self-contained, so any deploy workflow can call it: java-service-release.yml
# runs it after ecs-deploy.sh, and the app-owned ecs-deploy.yml uses it too. Arguments:
#   <cluster> <service>  the ECS cluster and service (names, from the caller's variables)
#   <digest>             sha256:<64 hex>, the image that should be running
#   <since-iso>          when the deployment started, UTC, YYYY-MM-DDTHH:MM:SSZ
#   <log-group>          the service's CloudWatch log group
#   <alarm-prefix>       the name prefix of the service's CloudWatch alarms
#   <alarm-prefix-2>     optional: a second alarm name prefix (e.g. the portal's RUM alarms),
#                        checked the same way; empty or absent checks only <alarm-prefix>
#
# The service's containers are those of the running tasks' task definition that log to
# <log-group> with the awslogs driver; each MUST set awslogs-stream-prefix, or the script exits 2
# (it never falls back to scanning the whole group, where tasks of the old deployment also log).
#
# Checks (all run; each failure is named):
#   digest      every running task's service containers run <digest>, or one of the child
#               manifests of <digest> when it is an image index (ECS can record the platform
#               manifest of a multi-arch image). The index is read only on a mismatch, with
#               aws ecr batch-get-image in the repository of the service container's image. At
#               least one task must run, except when the service's desiredCount is 0 and no task
#               runs (a service scaled to zero, e.g. before its first release): then it passes
#               with "no task to check: desired count 0".
#   deployment  the PRIMARY deployment's rolloutState is COMPLETED, and the service's
#               runningCount equals its desiredCount. ECS can report IN_PROGRESS for a few
#               seconds after the service is stable (.github#50), so while it is IN_PROGRESS the
#               service is re-read every PDC_ROLLOUT_POLL_SECONDS (default 10) for at most
#               PDC_ROLLOUT_WAIT_SECONDS (default 300) before any check runs; FAILED or a
#               timeout fails the check, and every check uses the last read.
#   logs        no log event matching ERROR at or after <since-iso> in the log streams of the
#               PRIMARY deployment's tasks (startedBy = the deployment id), running or stopped
#               (crash-replaced during the rollout; a stopped task that never started, with no
#               startedAt or no container runtimeId, has no stream and is skipped), named by the
#               awslogs convention
#               <awslogs-stream-prefix>/<container name>/<task id>, 100 streams per call. With
#               desiredCount 0, no running task and no such stream, it passes the same way as digest.
#   alarms      at least one CloudWatch alarm's name starts with <alarm-prefix> (else exit 2), and
#               none of them is in state ALARM; the same again for <alarm-prefix-2> when it is set
#
# AWS: read-only (ecs describe-services, list-tasks, describe-tasks, describe-task-definition;
# ecr batch-get-image; logs filter-log-events; cloudwatch describe-alarms) with the caller's
# credentials and region.
# Output: one "PASS <check>" or "FAIL <check>: <why>" line per check on stdout (and an ::error::
# per failure on stderr).
# Exit: 0 all pass; 1 a check failed; 2 an AWS read failed, the log configuration is missing or
# no alarm has the prefix (the checks are then unknown); 64 usage.
set -uo pipefail
usage() {
  echo "post-deploy-checks: $1" >&2
  echo "usage: post-deploy-checks.sh <cluster> <service> <sha256:digest> <since-iso> <log-group> <alarm-prefix> [<alarm-prefix-2>]" >&2
  exit 64
}
[ $# -eq 6 ] || [ $# -eq 7 ] || usage "expected 6 or 7 arguments, got $#"
cluster=$1 service=$2 digest=$3 since=$4 group=$5 prefix=$6 prefix2=${7-}
NAME_RE='^[A-Za-z0-9][A-Za-z0-9_./:-]*$'
[[ $cluster =~ $NAME_RE ]] || usage "bad cluster '$cluster'"
[[ $service =~ $NAME_RE ]] || usage "bad service '$service'"
[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || usage "digest must be sha256:<64 hex> (got '$digest')"
[[ $since =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || usage "since must be UTC YYYY-MM-DDTHH:MM:SSZ (got '$since')"
[[ $group =~ ^[A-Za-z0-9_./#-]+$ ]] || usage "bad log group '$group'"
[ -n "$prefix" ] && [[ $prefix != *[[:space:]]* ]] || usage "alarm-prefix must be non-empty, with no spaces (got '$prefix')"
[[ $prefix2 != *[[:space:]]* ]] || usage "alarm-prefix-2 must have no spaces (got '$prefix2')"
# GNU date (runners), else BSD date (macOS).
secs=$(date -u -d "$since" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$since" +%s 2>/dev/null) \
  || usage "cannot read the time '$since'"
since_ms=$((secs * 1000))
TYPES=(application/vnd.oci.image.index.v1+json application/vnd.docker.distribution.manifest.list.v2+json
       application/vnd.oci.image.manifest.v1+json application/vnd.docker.distribution.manifest.v2+json)

err=$(mktemp); trap 'rm -f "$err"' EXIT
failed=0
readerr() { echo "::error::post-deploy-checks: cannot $1: $(head -n 1 "$err")" >&2; exit 2; }
unknown() { echo "::error::post-deploy-checks: $1" >&2; exit 2; }
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; echo "::error::post-deploy-checks: $1: $2" >&2; failed=1; }

# --- Reads.
svc=$(aws ecs describe-services --cluster "$cluster" --services "$service" --output json 2>"$err") \
  || readerr "describe $service"
jq -e '.services[0]' <<<"$svc" >/dev/null 2>&1 || unknown "$service not found in $cluster"
primary=$(jq -c '[.services[0].deployments[]? | select(.status == "PRIMARY")][0] // {}' <<<"$svc")
# Wait out a rollout ECS still reports as IN_PROGRESS (.github#50): bounded, re-reading the service.
WAIT=${PDC_ROLLOUT_WAIT_SECONDS:-300} POLL=${PDC_ROLLOUT_POLL_SECONDS:-10}
[[ $WAIT =~ ^[0-9]+$ && $POLL =~ ^[1-9][0-9]*$ ]] || usage "PDC_ROLLOUT_WAIT_SECONDS must be a whole number and PDC_ROLLOUT_POLL_SECONDS a positive one"
waited=0
while [ "$(jq -r '.rolloutState // "none"' <<<"$primary")" = IN_PROGRESS ] && [ "$waited" -lt "$WAIT" ]; do
  sleep "$POLL"; waited=$((waited + POLL))
  svc=$(aws ecs describe-services --cluster "$cluster" --services "$service" --output json 2>"$err") \
    || readerr "describe $service"
  jq -e '.services[0]' <<<"$svc" >/dev/null 2>&1 || unknown "$service not found in $cluster"
  primary=$(jq -c '[.services[0].deployments[]? | select(.status == "PRIMARY")][0] // {}' <<<"$svc")
done
[ "$waited" -eq 0 ] || echo "post-deploy-checks: waited ${waited}s for the rollout (now $(jq -r '.rolloutState // "none"' <<<"$primary"))" >&2
# tasks_of <RUNNING|STOPPED>: {"tasks": [...]} of the service's tasks in that desired status;
# describe-tasks takes at most 100 tasks per call.
tasks_of() {
  local arns a i out='{"tasks":[]}' page list=()
  arns=$(aws ecs list-tasks --cluster "$cluster" --service-name "$service" --desired-status "$1" --output json 2>"$err") \
    || readerr "list the $1 tasks of $service"
  while IFS= read -r a; do [ -z "$a" ] || list+=("$a"); done < <(jq -r '.taskArns[]?' <<<"$arns")
  for ((i = 0; i < ${#list[@]}; i += 100)); do
    page=$(aws ecs describe-tasks --cluster "$cluster" --tasks "${list[@]:i:100}" --output json 2>"$err") \
      || readerr "describe the tasks of $service"
    out=$(jq -c -n --argjson a "$out" --argjson b "$page" '{tasks: ($a.tasks + ($b.tasks // []))}')
  done
  echo "$out"
}
tasks=$(tasks_of RUNNING) || exit 2
# Tasks the deployment started that have stopped (replaced after a crash during the rollout).
stopped=$(tasks_of STOPPED) || exit 2
ntasks=$(jq '.tasks | length' <<<"$tasks")
td=$(jq -r '.taskDefinition // empty' <<<"$primary")
[ -n "$td" ] || td=$(jq -r '.services[0].taskDefinition // empty' <<<"$svc")
[ -n "$td" ] || unknown "$service has no task definition"
tdj=$(aws ecs describe-task-definition --task-definition "$td" --output json 2>"$err") \
  || readerr "read the task definition $td"
# The service's containers: "<name> <stream prefix> <image>" for each container logging to <group>.
mine=$(jq -r --arg g "$group" '.taskDefinition.containerDefinitions[]?
  | select(.logConfiguration.logDriver == "awslogs" and .logConfiguration.options["awslogs-group"] == $g)
  | "\(.name) \(.logConfiguration.options["awslogs-stream-prefix"] // "-") \(.image)"' <<<"$tdj")
[ -n "$mine" ] || unknown "no container of $td logs to $group with the awslogs driver (logConfiguration missing): the ERROR scan needs the new tasks' awslogs streams and never scans the whole group"
noprefix=$(awk '$2 == "-" { print $1 }' <<<"$mine")
[ -z "$noprefix" ] || unknown "container(s) $(paste -sd, - <<<"$noprefix") of $td set no awslogs-stream-prefix, so the new tasks' log streams cannot be named; the whole group is never scanned"
names=$(awk '{ print $1 }' <<<"$mine" | jq -R . | jq -s -c .)

# --- digest
# wrong_tasks <allowed JSON array>: "<task id> runs <digests>" for each task whose service
# containers do not all run an allowed digest.
wrong_tasks() {
  jq -r --argjson ok "$1" --argjson n "$names" '.tasks[]
    | [.containers[]? | select(.name as $c | $n | index($c)) | .imageDigest] as $ds
    | select(($ds | length) == 0 or any($ds[]; . as $d | $ok | index($d) | not))
    | "\(.taskArn | split("/") | last) runs \($ds | join(",") | if . == "" then "no service container" else . end)"' <<<"$tasks"
}
# A service scaled to zero (desiredCount 0, e.g. before its first release, infrastructure-live#160)
# runs no task, so there is nothing to check; with any task desired, none running is a failure.
desired=$(jq -r '.services[0].desiredCount // "unknown"' <<<"$svc")
idle=0; [ "$ntasks" -eq 0 ] && [ "$desired" = 0 ] && idle=1  # a missing desiredCount is not 0
if [ "$idle" = 1 ]; then
  ok "digest (no task to check: desired count 0)"
elif [ "$ntasks" -eq 0 ]; then
  bad digest "no task of $service is running"
else
  allowed=$(jq -n -c --arg d "$digest" '[$d]')
  wrong=$(wrong_tasks "$allowed")
  if [ -n "$wrong" ]; then
    # Maybe a multi-arch index: ECS may run one of its child manifests.
    img=$(awk 'NR == 1 { print $3 }' <<<"$mine")
    repo=${img%@*}; repo=${repo#*/}; [[ ${repo##*/} != *:* ]] || repo=${repo%:*}
    idx=$(aws ecr batch-get-image --repository-name "$repo" --image-ids "imageDigest=$digest" \
      --accepted-media-types "${TYPES[@]}" --output json 2>"$err") || readerr "read the image $repo@$digest"
    manifest=$(jq -r '.images[0].imageManifest // empty' <<<"$idx" 2>/dev/null)
    [ -n "$manifest" ] || unknown "$repo@$digest is not in ECR, so its child manifests cannot be read"
    allowed=$(jq -c --arg d "$digest" '[$d] + [.manifests[]?.digest]' <<<"$manifest" 2>/dev/null) \
      || unknown "cannot read the manifest of $repo@$digest"
    wrong=$(wrong_tasks "$allowed")
  fi
  if [ -n "$wrong" ]; then bad digest "not every task runs $digest (or a child manifest of it): $(paste -sd';' - <<<"$wrong")"
  else ok "digest ($ntasks tasks run $digest)"; fi
fi

# --- deployment
rollout=$(jq -r '.rolloutState // "none"' <<<"$primary")
running=$(jq -r '.services[0].runningCount // 0' <<<"$svc") desired=$(jq -r '.services[0].desiredCount // 0' <<<"$svc")
if [ "$rollout" != COMPLETED ]; then bad deployment "the primary deployment is $rollout, not COMPLETED$( [ "$rollout" != IN_PROGRESS ] || echo " after waiting ${waited}s")"
elif [ "$running" != "$desired" ]; then bad deployment "$running of $desired desired tasks running"
else ok "deployment COMPLETED ($running of $desired tasks)"; fi

# --- logs: only the PRIMARY deployment's tasks' streams, running or stopped.
pid=$(jq -r '.id // empty' <<<"$primary")
streams=()
while IFS= read -r s; do [ -z "$s" ] || streams+=("$s"); done < <(
  jq -r -s --arg p "$pid" '[.[0].tasks[], (.[1].tasks[] | select(.startedAt != null and any(.containers[]?; .runtimeId != null)))
      | select(.startedBy == $p) | .taskArn | split("/") | last] | unique | .[]' <<<"$tasks$stopped" |
  while IFS= read -r t; do awk -v t="$t" '{ print $2 "/" $1 "/" t }' <<<"$mine"; done)
if [ "${#streams[@]}" -eq 0 ] && [ "$idle" = 1 ]; then
  ok "logs (no task to check: desired count 0)"
elif [ "${#streams[@]}" -eq 0 ]; then
  bad logs "no task of the primary deployment ${pid:-?} is running, so there is no log stream to check"
else
  n=0 first=""
  for ((i = 0; i < ${#streams[@]}; i += 100)); do
    ev=$(aws logs filter-log-events --log-group-name "$group" --start-time "$since_ms" --filter-pattern ERROR \
      --log-stream-names "${streams[@]:i:100}" --output json 2>"$err") || readerr "read the log group $group"
    k=$(jq --argjson s "$since_ms" '[.events[]? | select(.timestamp >= $s)] | length' <<<"$ev")
    [ -n "$first" ] || first=$(jq -r --argjson s "$since_ms" '[.events[]? | select(.timestamp >= $s)][0].message // empty' <<<"$ev")
    n=$((n + k))
  done
  if [ "$n" -gt 0 ]; then bad logs "$n ERROR line(s) in the new tasks' streams of $group since $since, e.g.: $(head -n 1 <<<"$first" | cut -c1-300)"
  else ok "logs (no ERROR line in ${#streams[@]} new task stream(s) of $group since $since)"; fi
fi

# --- alarms: each prefix must name alarms (in any state; the CLI pages through them all), and
# none of them may be in ALARM.
check_alarms() {
  local p=$1 al nal alarming
  al=$(aws cloudwatch describe-alarms --alarm-name-prefix "$p" --alarm-types MetricAlarm CompositeAlarm --output json 2>"$err") \
    || readerr "read the alarms $p*"
  nal=$(jq '[.MetricAlarms[]?, .CompositeAlarms[]?] | length' <<<"$al")
  [ "$nal" -gt 0 ] || unknown "no alarm named $p* exists, so the alarm check would pass on nothing: check the alarm prefix"
  alarming=$(jq -r '[.MetricAlarms[]?, .CompositeAlarms[]? | select(.StateValue == "ALARM") | .AlarmName] | join(", ")' <<<"$al")
  if [ -n "$alarming" ]; then bad alarms "in ALARM: $alarming"
  else ok "alarms (none of the $nal alarms $p* in ALARM)"; fi
}
check_alarms "$prefix"
[ -z "$prefix2" ] || check_alarms "$prefix2"

exit "$failed"
