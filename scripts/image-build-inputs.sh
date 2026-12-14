#!/usr/bin/env bash
# image-build-inputs.sh: checks java-service-image.yml's build inputs and prints the build job's
# step outputs (GITHUB_OUTPUT format) on stdout. Inputs come from the environment:
#   GRADLE          true (build with Gradle first, as before) or false (no JDK, no Gradle: the
#                   Dockerfile does the whole build, e.g. a JavaScript front end)
#   HAS_TOKEN       true when the packages-read-token secret was passed (required when GRADLE=true)
#   DOCKERFILE      path of the Dockerfile, relative to the repo root, no ".."
#   BUILD_ARGS      newline-separated NAME=value lines (blank lines dropped, CRs stripped);
#                   {sha_tag} in a value becomes sha-<first 7 of GITHUB_SHA>
#   FORBIDDEN_GLOB  empty, or a file-name glob (find -name, no "/" or spaces) no file in the image may match
#   ARTIFACT_PATH   empty, or <stage>:<absolute path>: a path in a named build stage to upload
#   ARTIFACT_NAME   the artifact's name (set exactly when ARTIFACT_PATH is); {sha_tag} as above
#   PLATFORMS       comma-separated linux/<arch>[/<variant>] list for the push
#   GITHUB_SHA      the commit being built (40 hex)
# Outputs: dockerfile, build-args (multi-line), forbidden-glob, artifact-stage, artifact-src,
# artifact-name, platforms, check-platform (the first platform: the one local checks build).
# Exit: 0 ok; 64 a bad input (named on stderr as an ::error::).
set -uo pipefail
bad() { echo "::error::$1" >&2; exit 64; }

gradle=${GRADLE:-} has_token=${HAS_TOKEN:-} dockerfile=${DOCKERFILE:-} args=${BUILD_ARGS:-}
glob=${FORBIDDEN_GLOB:-} apath=${ARTIFACT_PATH:-} aname=${ARTIFACT_NAME:-} platforms=${PLATFORMS:-} sha=${GITHUB_SHA:-}

[[ $sha =~ ^[0-9a-f]{40}$ ]] || bad "GITHUB_SHA must be 40 hex (got '$sha')"
sha_tag="sha-${sha::7}"
case "$gradle" in
  true) [ "$has_token" = true ] || bad "packages-read-token is required when gradle is true (the Gradle build reads GitHub Packages)" ;;
  false) ;;
  *) bad "gradle must be true or false (got '$gradle')" ;;
esac
{ [[ $dockerfile =~ ^[A-Za-z0-9._][A-Za-z0-9._/-]*$ ]] && [[ /$dockerfile/ != */../* ]]; } \
  || bad "dockerfile must be a path inside the repo, [A-Za-z0-9._/-], no '..' (got '$dockerfile')"

out_args=""
while IFS= read -r line || [ -n "$line" ]; do
  line=${line%$'\r'}
  [ -n "$line" ] || continue
  [[ $line =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || bad "build-args: each line must be NAME=value (got '$line')"
  out_args+="${line//\{sha_tag\}/$sha_tag}"$'\n'
done <<<"$args"

[ -z "$glob" ] || [[ $glob =~ ^[^[:space:]/]+$ ]] || bad "forbidden-glob must be a file-name glob with no '/' or spaces (got '$glob')"

stage="" src=""
if [ -n "$apath" ] || [ -n "$aname" ]; then
  [ -n "$apath" ] && [ -n "$aname" ] || bad "artifact-path and artifact-name go together (got path '$apath', name '$aname')"
  stage=${apath%%:*} src=${apath#*:}
  [[ $apath == *:* && $stage =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || bad "artifact-path must be <stage>:<absolute path> (got '$apath')"
  { [[ $src =~ ^/[A-Za-z0-9._/-]+$ ]] && [[ $src/ != */../* ]]; } || bad "artifact-path's path must be absolute, [A-Za-z0-9._/-], no '..' (got '$src')"
  aname=${aname//\{sha_tag\}/$sha_tag}
  [[ $aname =~ ^[A-Za-z0-9._-]+$ ]] || bad "artifact-name must be [A-Za-z0-9._-] (got '$aname')"
fi

P='linux/[a-z0-9]+(/v[0-9]+)?'
[[ $platforms =~ ^$P(,$P)*$ ]] || bad "platforms must be a comma-separated list of linux/<arch>[/<variant>] (got '$platforms')"

delim="EOF_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
echo "dockerfile=$dockerfile"
printf 'build-args<<%s\n%s%s\n' "$delim" "$out_args" "$delim"
echo "forbidden-glob=$glob"
echo "artifact-stage=$stage"
echo "artifact-src=$src"
echo "artifact-name=$aname"
echo "platforms=$platforms"
echo "check-platform=${platforms%%,*}"
