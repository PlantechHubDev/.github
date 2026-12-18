# Sourced by pth-sim.sh and deployed-sha.sh. gh_token_fresh: when PTH_GH_TOKEN_CMD (contract K3: a
# command printing a GitHub token valid for at least 10 more minutes, caching and refetching by
# itself) is set, run it and export the result as GH_TOKEN; call it right before each use of gh,
# because a run outlives one token (GitHub App tokens last an hour). Unset: does nothing, so gh
# keeps the runner's own login. Returns 1 when the command fails or prints nothing. Never prints
# the token. In Actions every token it exports is masked through PTH_MASK_FD, the high fd pth-sim.sh
# allocates on its stderr (the same channel the gh shim and the git helper use). No such fd: no mask,
# and the token is written nowhere (never to stderr or stdout).
gh_mask() {
  [ -n "${GITHUB_ACTIONS:-}" ] && [[ ${PTH_MASK_FD:-} =~ ^[0-9]+$ ]] || return 0
  { printf '::add-mask::%s\n' "$1" >&"$PTH_MASK_FD"; } 2>/dev/null
  return 0
}
gh_token_fresh() {
  [ -n "${PTH_GH_TOKEN_CMD:-}" ] || return 0
  local t
  if ! t=$(bash -c "$PTH_GH_TOKEN_CMD" 2>/dev/null) || [ -z "$t" ]; then return 1; fi
  gh_mask "$t"
  export GH_TOKEN=$t
}
