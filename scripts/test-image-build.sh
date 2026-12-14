#!/usr/bin/env bash
# Tests the build inputs of java-service-image.yml: image-build-inputs.sh (checks the inputs and
# writes the build job's step outputs), forbidden-files.sh (fails when a file in the built image
# matches a glob), and the workflow's own structure (with gradle false, the JDK and Gradle steps
# are skipped; with every input at its default, the push step builds exactly as before).
# No docker, AWS or network.
# Usage: bash scripts/test-image-build.sh   (exit 0 when every case passes)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WF=$HERE/../.github/workflows/java-service-image.yml
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
SHA=1234567890abcdef1234567890abcdef12345678
status=0

pass() { echo "PASS $1"; }
fail() { echo "FAIL $1: $2"; status=1; }
# inputs <name> <want-exit> [VAR=value...]: image-build-inputs.sh with today's defaults, overridden
# by the given variables; stdout in $out, stderr in $errout.
inputs() {
  local name=$1 want=$2; shift 2
  out=$(env -i PATH="$PATH" GRADLE=true DOCKERFILE=Dockerfile BUILD_ARGS="" FORBIDDEN_GLOB="" \
    ARTIFACT_PATH="" ARTIFACT_NAME="" PLATFORMS=linux/amd64,linux/arm64 HAS_TOKEN=true GITHUB_SHA=$SHA \
    "$@" bash "$HERE/image-build-inputs.sh" 2>"$T/err"); code=$?
  errout=$(cat "$T/err")
  if [ "$code" = "$want" ]; then pass "$name"; else fail "$name" "exit $code want $want; stdout: $out; stderr: $errout"; fi
}
has()  { if [[ $out == *"$2"* ]]; then pass "$1"; else fail "$1" "stdout lacks '$2': $out"; fi; }
hasnt() { if [[ $out == *"$2"* ]]; then fail "$1" "stdout has '$2': $out"; else pass "$1"; fi; }
says() { if [[ $errout == *"$2"* ]]; then pass "$1"; else fail "$1" "stderr lacks '$2': $errout"; fi; }

# --- defaults: today's build (gradle on, ./Dockerfile, no build args, multi-arch, no extra checks)
inputs "defaults: exit 0" 0
has "defaults: Dockerfile" "dockerfile=Dockerfile"
has "defaults: both platforms" "platforms=linux/amd64,linux/arm64"
has "defaults: first platform for local checks" "check-platform=linux/amd64"
has "defaults: empty build args" $'build-args<<'
has "defaults: no forbidden check" "forbidden-glob="$'\n'
has "defaults: no artifact" "artifact-stage="$'\n'
inputs "defaults: gradle without the packages token exits 64" 64 HAS_TOKEN=false
says "defaults: names the token" "packages-read-token"

# --- gradle false (the portal): no JDK, no Gradle, no token needed
P_ARGS=$'RELEASE_ID={sha_tag}\nRUM_APP_MONITOR_ID=00000000-0000-0000-0000-000000000000\nRUM_IDENTITY_POOL_ID='
inputs "gradleFalse: exit 0 without the packages token" 0 GRADLE=false HAS_TOKEN=false DOCKERFILE=Dockerfile.master \
  BUILD_ARGS="$P_ARGS" FORBIDDEN_GLOB='*.map' ARTIFACT_PATH=build-stage:/app/sourcemaps ARTIFACT_NAME='sourcemaps-{sha_tag}' PLATFORMS=linux/amd64
has "gradleFalse: dockerfile" "dockerfile=Dockerfile.master"
has "gradleFalse: {sha_tag} becomes sha-<7>" "RELEASE_ID=sha-1234567"
has "gradleFalse: other args kept" "RUM_APP_MONITOR_ID=00000000-0000-0000-0000-000000000000"
has "gradleFalse: an empty value is kept" $'RUM_IDENTITY_POOL_ID=\n'
has "gradleFalse: forbidden glob" "forbidden-glob=*.map"
has "gradleFalse: artifact stage" "artifact-stage=build-stage"
has "gradleFalse: artifact source path" "artifact-src=/app/sourcemaps"
has "gradleFalse: artifact name with sha-<7>" "artifact-name=sourcemaps-sha-1234567"
has "gradleFalse: one platform" "platforms=linux/amd64"
hasnt "gradleFalse: no literal {sha_tag} left" "{sha_tag}"
inputs "gradleFalse: CRLF build args are accepted" 0 GRADLE=false BUILD_ARGS=$'A=1\r\nB=2\r\n'
has "gradleFalse: CR stripped" $'A=1\nB=2\n'
inputs "gradleFalse: blank lines are dropped" 0 GRADLE=false BUILD_ARGS=$'\nA=1\n\n'
has "gradleFalse: the arg is kept" $'\nA=1\n'
hasnt "gradleFalse: blank lines dropped" $'\n\n'
inputs "bad gradle value exits 64" 64 GRADLE=yes
says "bad gradle value: named" "gradle"

# --- bad inputs (64)
for d in /etc/Dockerfile ../Dockerfile 'docker/../../x' 'Docker file' ''; do
  inputs "dockerfile '$d' exits 64" 64 DOCKERFILE="$d"
done
inputs "dockerfile in a folder is fine" 0 DOCKERFILE=docker/Dockerfile.prod
for a in 'no-equals' '1A=x' 'A B=x' '=x'; do
  inputs "build arg '$a' exits 64" 64 BUILD_ARGS="$a"
done
says "build arg: names the line" "'=x'"
for g in 'a b' 'dir/*.map'; do
  inputs "forbidden glob '$g' exits 64" 64 FORBIDDEN_GLOB="$g"
done
inputs "artifact path without a name exits 64" 64 ARTIFACT_PATH=build-stage:/app/x
inputs "artifact name without a path exits 64" 64 ARTIFACT_NAME=x
for p in 'build-stage' 'build-stage:app/x' 'build stage:/app/x' 'build-stage:/app/../etc' ':/app/x'; do
  inputs "artifact path '$p' exits 64" 64 ARTIFACT_PATH="$p" ARTIFACT_NAME=x
done
inputs "artifact name with a slash exits 64" 64 ARTIFACT_PATH=build-stage:/app/x ARTIFACT_NAME=a/b
for p in 'linux/amd64 ' 'windows/amd64' 'linux/amd64,' ''; do
  inputs "platforms '$p' exits 64" 64 PLATFORMS="$p"
done
inputs "platforms with a variant are fine" 0 PLATFORMS=linux/amd64,linux/arm/v7
has "platforms with a variant: first is the check platform" "check-platform=linux/amd64"
inputs "a bad GITHUB_SHA exits 64" 64 GITHUB_SHA=abc

# --- forbidden-files.sh <root> <glob>
mkdir -p "$T/fs/usr/share/nginx/html/js" "$T/clean/usr/share/nginx/html"
: > "$T/fs/usr/share/nginx/html/js/app.js"; : > "$T/fs/usr/share/nginx/html/js/app.js.map"; : > "$T/clean/usr/share/nginx/html/index.html"
out=$(bash "$HERE/forbidden-files.sh" "$T/fs" '*.map' 2>&1); code=$?
if [ "$code" = 1 ]; then pass "forbidden: a match exits 1"; else fail "forbidden: a match exits 1" "exit $code: $out"; fi
has "forbidden: names the file inside the image" "/usr/share/nginx/html/js/app.js.map"
hasnt "forbidden: does not name the temp root" "$T/fs"
out=$(bash "$HERE/forbidden-files.sh" "$T/clean" '*.map' 2>&1); code=$?
if [ "$code" = 0 ]; then pass "forbidden: no match exits 0"; else fail "forbidden: no match exits 0" "exit $code: $out"; fi
out=$(bash "$HERE/forbidden-files.sh" "$T/missing" '*.map' 2>&1); code=$?
if [ "$code" = 64 ]; then pass "forbidden: a missing root exits 64"; else fail "forbidden: a missing root exits 64" "exit $code: $out"; fi
out=$(bash "$HERE/forbidden-files.sh" "$T/clean" 2>&1); code=$?
if [ "$code" = 64 ]; then pass "forbidden: a missing glob exits 64"; else fail "forbidden: a missing glob exits 64" "exit $code: $out"; fi

# --- the workflow's structure. Python 3 stdlib only (PyYAML is not on the runners): steps are read
# by indentation from the build job, which is plain block style.
step_field() { # step_field <step name> <key>: the value of <key> in that build-job step ("" if absent)
  python3 -I - "$WF" "$1" "$2" <<'PY'
import re, sys
path, name, key = sys.argv[1:]
lines = open(path).read().splitlines()
start = next(i for i, l in enumerate(lines) if l == "  build:")
end = next((i for i in range(start + 1, len(lines)) if re.match(r"^  \S", lines[i])), len(lines))
steps, cur = [], None
for l in lines[start:end]:
    m = re.match(r"^      - (.*)$", l)
    if m:
        cur = [m.group(1)]; steps.append(cur)
    elif cur is not None and l.startswith("        "):
        cur.append(l[8:])
for s in steps:
    if s[0] == f"name: {name}":
        # with: values are nested one level deeper; look at both levels
        for l in s[1:]:
            m = re.match(rf"^\s*{re.escape(key)}: (.*)$", l)
            if m:
                print(m.group(1)); sys.exit(0)
        print(""); sys.exit(0)
print("<no step>"); sys.exit(0)
PY
}
want_field() { local got; got=$(step_field "$2" "$3"); if [ "$got" = "$4" ]; then pass "$1"; else fail "$1" "step '$2' $3: '$got', want '$4'"; fi; }
for s in "Set up JDK" "Set up Gradle" "Build with Gradle"; do
  want_field "gradleFalse: '$s' runs only with gradle" "$s" if "inputs.gradle"
done
# shellcheck disable=SC2016  # literal ${{ }} workflow expressions
want_field "push: builds the checked Dockerfile" "Build and push multi-arch image" file '${{ steps.inputs.outputs.dockerfile }}'
# shellcheck disable=SC2016
want_field "push: passes the checked build args" "Build and push multi-arch image" build-args '${{ steps.inputs.outputs.build-args }}'
# shellcheck disable=SC2016
want_field "push: platforms from the input" "Build and push multi-arch image" platforms '${{ steps.inputs.outputs.platforms }}'
# shellcheck disable=SC2016
want_field "push: tag unchanged" "Build and push multi-arch image" tags '${{ steps.ecr.outputs.registry }}/${{ inputs.service-name }}:${{ steps.tag.outputs.sha_tag }}'
want_field "forbidden check: only when a glob is set" "No forbidden files in the image" if "steps.inputs.outputs.forbidden-glob != ''"
want_field "artifact: only when a path is set" "Upload the build-stage artifact" if "steps.inputs.outputs.artifact-stage != ''"
# Defaults that keep every existing caller's build as it is.
python3 -I - "$WF" > "$T/defaults" <<'PY'
import re, sys
lines = open(sys.argv[1]).read().splitlines()
cur = None
for l in lines:
    m = re.match(r"^      ([a-z0-9-]+):$", l)
    if m: cur = m.group(1); continue
    m = re.match(r"^        (type|default|required): (.*)$", l)
    if m and cur: print(f"{cur} {m.group(1)} {m.group(2)}")
PY
for d in "gradle type boolean" "gradle default true" "dockerfile default Dockerfile" "build-args default ''" \
         "forbidden-glob default ''" "artifact-path default ''" "artifact-name default ''" \
         "platforms default linux/amd64,linux/arm64" "packages-read-token required false"; do
  if grep -qxF -- "$d" "$T/defaults"; then pass "input default: $d"; else fail "input default: $d" "$(cat "$T/defaults")"; fi
done
exit $status
