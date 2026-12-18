# Sourced by pth-sim.sh and deployed-sha.sh. gh_token_fresh: when PTH_GH_TOKEN_CMD (contract K3: a
# command printing a GitHub token valid for at least 10 more minutes, caching and refetching by
# itself) is set, run it and export the result as GH_TOKEN; call it right before each use of gh,
# because a run outlives one token (GitHub App tokens last an hour). Unset: does nothing, so gh
# keeps the runner's own login. Returns 1 when the command fails or prints nothing. Never prints
# the token; in Actions a token not seen before is masked (a ::add-mask:: line on stderr, so call
# this as its own statement, outside any redirect or command substitution).
gh_token_fresh() {
  [ -n "${PTH_GH_TOKEN_CMD:-}" ] || return 0
  local t
  if ! t=$(bash -c "$PTH_GH_TOKEN_CMD" 2>/dev/null) || [ -z "$t" ]; then return 1; fi
  if [ -n "${GITHUB_ACTIONS:-}" ] && [ "$t" != "${GH_TOKEN:-}" ]; then printf '::add-mask::%s\n' "$t" >&2; fi
  export GH_TOKEN=$t
}
