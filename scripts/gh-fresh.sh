# Sourced by pth-sim.sh and deployed-sha.sh. gh_token_fresh: when PTH_GH_TOKEN_CMD (contract K3: a
# command printing a GitHub token valid for at least 10 more minutes, caching and refetching by
# itself) is set, run it and export the result as GH_TOKEN; call it right before each use of gh,
# because a run outlives one token (GitHub App tokens last an hour). Unset: does nothing, so gh
# keeps the runner's own login. Returns 1 when the command fails or prints nothing. Never prints
# the token. In Actions every token it exports is masked through PTH_MASK_FD, the high fd pth-sim.sh
# allocates on its stderr (the same channel the gh shim and the git helper use). No such fd: no mask,
# and the token is written nowhere (never to stderr or stdout).
# gh_alloc_mask_fd_scan: for bash older than 4.1 (no {var} redirection): the highest free fd from 63
# down to 10, opened on stderr and set in PTH_MASK_FD. None free: PTH_MASK_FD stays unset (return 1),
# so masking is skipped; never fd 9 or lower, which a child may use for its own lock.
gh_alloc_mask_fd_scan() {
  local fd=63
  unset PTH_MASK_FD
  while [ "$fd" -ge 10 ] && [ -e "/dev/fd/$fd" ]; do fd=$((fd - 1)); done
  [ "$fd" -ge 10 ] || return 1
  eval "exec $fd>&2" && PTH_MASK_FD=$fd
}
# gh_alloc_mask_fd: PTH_MASK_FD = a high fd on the run's stderr (bash 4.1+ allocates one; older bash scans).
gh_alloc_mask_fd() {
  if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 1) )); then
    eval 'exec {PTH_MASK_FD}>&2' || unset PTH_MASK_FD
  else
    gh_alloc_mask_fd_scan
  fi
}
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
