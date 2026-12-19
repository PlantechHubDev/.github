#!/usr/bin/env bash
# Guards the name of the aggregate check. A workflow that runs on `push` and has a job (or a
# job `name:`) producing `ci-ok` must name it `ci-ok (push)` (or the conditional
# `${{ github.event_name == 'push' && 'ci-ok (push)' || 'ci-ok' }}`), never plain `ci-ok`:
# a push run's ci-ok could otherwise satisfy the PR's required `ci-ok` check.
# Also checks the README's trunk `ci.yml` example: it MUST NOT run on `push` and MUST have a
# job whose id is `ci-ok`.
# Python 3 stdlib only (PyYAML is not on the runners): the `on:` block and job headers are
# read by indentation, which is enough for the plain block style these workflows use.
# Usage: bash scripts/test-workflow-names.sh   (exit 0 when every case passes)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
FIX="$HERE/fixtures/workflow-names"
status=0

pass() { echo "PASS $1"; }
fail() { echo "FAIL $1: $2"; status=1; }

# check_names <workflow|readme> <file>: exit 0 clean, 1 with a message naming the file.
check_names() {
  python3 -I - "$1" "$2" <<'PY'
import re, sys

mode, path = sys.argv[1], sys.argv[2]
base = path.rsplit("/", 1)[-1]
COND = "${{ github.event_name == 'push' && 'ci-ok (push)' || 'ci-ok' }}"


def lines_of(text):
    out = []
    for raw in text.splitlines():
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        out.append((len(raw) - len(raw.lstrip(" ")), raw.strip()))
    return out


def block(lines, key):
    """(inline value, child lines) of a top-level `key:`; None when absent."""
    for i, (ind, s) in enumerate(lines):
        m = re.match(r"""^["']?%s["']?\s*:\s*(.*)$""" % key, s)
        if ind == 0 and m:
            kids = []
            for j, s2 in lines[i + 1:]:
                if j == 0:
                    break
                kids.append((j, s2))
            return m.group(1), kids
    return None


def runs_on_push(lines):
    b = block(lines, "on")
    if b is None:
        return False
    inline, kids = b
    if inline:
        return "push" in re.split(r"[\s,\[\]{}]+", inline.split(" #")[0])
    if not kids:
        return False
    top = min(i for i, _ in kids)
    return any(re.match(r"^(-\s+)?push\s*(:|$)", s) for i, s in kids if i == top)


def jobs(lines):
    b = block(lines, "jobs")
    if b is None:
        return []
    _, kids = b
    if not kids:
        return []
    top = min(i for i, _ in kids)
    res = []
    for i, s in kids:
        m = re.match(r"^([A-Za-z0-9_-]+)\s*:\s*$", s)
        if i == top and m:
            res.append([m.group(1), None, top])
        elif res and i == res[-1][2] + (min(k for k, _ in kids if k > top) - top) and s.startswith("name:"):
            v = s[5:].strip()
            if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                v = v[1:-1]
            res[-1][1] = v
    return res


def push_problems(text):
    lines = lines_of(text)
    if not runs_on_push(lines):
        return []
    bad = []
    for jid, name, _ in jobs(lines):
        shown = name if name is not None else jid
        if name is None:
            producing = jid == "ci-ok"
        else:
            producing = "ci-ok" in name
        if producing and " ".join(shown.split()) not in ("ci-ok (push)", COND):
            bad.append(jid)
    return bad


def fail(msg):
    print("%s: %s" % (base, msg))
    raise SystemExit(1)


def queue_guard(block_text):
    """The trunk example's ci-ok: allowed-skips names test, and a step that, on merge_group,
    fails unless needs.image.result and needs.pth-sim.result are success, both through env.
    Returns (image var, sim var, run script) or an error message."""
    raw = block_text.splitlines()
    st = next((i for i, l in enumerate(raw) if re.match(r"^  ci-ok:\s*$", l)), None)
    if st is None:
        return "the trunk ci.yml example needs a job id ci-ok"
    job = []
    for l in raw[st + 1:]:
        if l.strip() and len(l) - len(l.lstrip(" ")) <= 2:
            break
        job.append(l)
    text = "\n".join(job)
    m = re.search(r"^\s+allowed-skips:\s*(.*)$", text, re.M)
    if not m or "test" not in re.split(r"[\s,]+", m.group(1)):
        return "the trunk ci.yml example's ci-ok needs test in allowed-skips (java-service-ci's test job skips for Dependabot)"
    iv = re.search(r"^\s+([A-Z_]+):\s*\$\{\{\s*needs\.image\.result\s*\}\}\s*$", text, re.M)
    sv = re.search(r"^\s+([A-Z_]+):\s*\$\{\{\s*needs\.pth-sim\.result\s*\}\}\s*$", text, re.M)
    run, inrun, rind = [], False, 0
    for l in job:
        if inrun:
            if l.strip() and len(l) - len(l.lstrip(" ")) <= rind:
                break
            run.append(l.strip())
            continue
        if re.match(r"^\s+run:\s*\|\s*$", l) and "merge_group" in "\n".join(job[job.index(l):]):
            inrun, rind = True, len(l) - len(l.lstrip(" "))
    script = "\n".join(run)
    if not (iv and sv and "merge_group" in script and "${{" not in script):
        return ("the trunk ci.yml example's ci-ok needs a merge_group guard step: on merge_group, fail unless "
                "needs.image.result and needs.pth-sim.result are success (values through env)")
    return iv.group(1), sv.group(1), script


text = open(path, encoding="utf-8").read()
if mode == "guard":
    # Print the trunk example's guard as "<image var> <sim var>" then its run script.
    blocks = re.findall(r"^```ya?ml\n(.*?)^```", text, re.S | re.M)
    trunk = [b for b in blocks if "merge_group" in b and re.search(r"^jobs:", b, re.M)]
    g = queue_guard(trunk[0]) if trunk else "no trunk example"
    if isinstance(g, str):
        fail(g)
    print("%s %s" % (g[0], g[1]))
    print(g[2])
    raise SystemExit(0)
if mode == "workflow":
    bad = push_problems(text)
    if bad:
        fail("runs on push but job %s produces plain 'ci-ok'; name it %s or 'ci-ok (push)'" % (", ".join(bad), COND))
else:
    blocks = re.findall(r"^```ya?ml\n(.*?)^```", text, re.S | re.M)
    trunk = [b for b in blocks if "merge_group" in b and re.search(r"^jobs:", b, re.M)]
    if not trunk:
        fail("no trunk ci.yml example (a yaml block with merge_group and jobs) found")
    for b in trunk:
        lines = lines_of(b)
        if runs_on_push(lines):
            fail("the trunk ci.yml example must not run on push (a push run's ci-ok must not satisfy the PR check)")
        if not any(j[0] == "ci-ok" for j in jobs(lines)):
            fail("the trunk ci.yml example needs a job id ci-ok")
        g = queue_guard(b)
        if isinstance(g, str):
            fail(g)
    for b in blocks:
        bad = push_problems(b)
        if bad:
            fail("a yaml example runs on push but job %s produces plain 'ci-ok'" % ", ".join(bad))
PY
}

# expect <name> <want-exit> <mode> <file> [text the message must contain]
expect() {
  local name=$1 want=$2 mode=$3 file=$4 text=${5:-} out code
  out=$(check_names "$mode" "$file" 2>&1); code=$?
  if [ "$code" != "$want" ]; then fail "$name" "exit $code want $want; output: $out"; return; fi
  if [ -n "$text" ] && [[ $out != *"$text"* ]]; then fail "$name" "output lacks '$text': $out"; return; fi
  pass "$name"
}

for f in "$FIX"/good-*.yml; do expect "fixture ok: $(basename "$f")" 0 workflow "$f"; done
for f in "$FIX"/bad-*.yml; do expect "fixture rejected: $(basename "$f")" 1 workflow "$f" "$(basename "$f")"; done
expect "readme fixture ok" 0 readme "$FIX/readme-good.md"
expect "readme fixture: push in on" 1 readme "$FIX/readme-bad-push.md" "must not run on push"
expect "readme fixture: no ci-ok job id" 1 readme "$FIX/readme-no-ciok-id.md" "job id ci-ok"
expect "readme fixture: no example" 1 readme "$FIX/readme-missing.md" "no trunk ci.yml example"
expect "readme fixture: ci-ok without the queue guard" 1 readme "$FIX/readme-no-queue-guard.md" "merge_group guard"
expect "readme fixture: test not in allowed-skips" 1 readme "$FIX/readme-no-test-skip.md" "test in allowed-skips"
# guardcheck <name> <want-exit> <event> <image result> <sim result>: run the README trunk
# example's ci-ok guard step with those values.
guardcheck() {
  local name=$1 want=$2 g vars script out code
  g=$(check_names guard "$ROOT/README.md") || { fail "$name" "cannot read the guard: $g"; return; }
  vars=$(printf '%s\n' "$g" | head -n 1); script=$(printf '%s\n' "$g" | tail -n +2)
  out=$(env "GITHUB_EVENT_NAME=$3" "${vars% *}=$4" "${vars#* }=$5" bash -e -c "$script" 2>&1); code=$?
  if [ "$code" != "$want" ]; then fail "$name" "exit $code want $want; output: $out"; return; fi
  pass "$name"
}

for f in "$ROOT"/.github/workflows/*.yml; do expect "repo workflow: $(basename "$f")" 0 workflow "$f"; done
expect "repo README trunk example" 0 readme "$ROOT/README.md"
guardcheck "README ci-ok guard: queue, both passed" 0 merge_group success success
guardcheck "README ci-ok guard: queue, pth-sim skipped fails" 1 merge_group success skipped
guardcheck "README ci-ok guard: queue, image failed fails" 1 merge_group failure skipped
guardcheck "README ci-ok guard: queue, pth-sim cancelled fails" 1 merge_group success cancelled
guardcheck "README ci-ok guard: pull_request, both skipped passes" 0 pull_request skipped skipped

# --- pth-sim.yml keeps the self-hosted pth-test runner to merge-queue runs at a release tag.
# pthsim <file> <check|step>: "check" exits 0 when the pth-sim job has the job-level
# `if: github.event_name == 'merge_group'`, timeout-minutes 175 (.github#62), and a first step (before any
# checkout) that takes checks-ref through env CHECKS_REF; else 1 with a message. "step" prints
# that first step's run script, so the test can run it.
pthsim() {
  python3 -I - "$1" "$2" <<'PY'
import re, sys

path, mode = sys.argv[1], sys.argv[2]
raw = open(path, encoding="utf-8").read().splitlines()


def ind(l):
    return len(l) - len(l.lstrip(" "))


def fail(msg):
    print("%s: %s" % (path.rsplit("/", 1)[-1], msg))
    raise SystemExit(1)


# The pth-sim job's lines (under top-level jobs:).
start = next((i for i, l in enumerate(raw) if re.match(r"^  pth-sim:\s*$", l)), None)
if start is None:
    fail("no job pth-sim")
job = []
for l in raw[start + 1:]:
    if l.strip() and ind(l) <= 2:
        break
    job.append(l)
keys = {}
for l in job:
    m = re.match(r"^    ([a-z-]+):\s*(.*?)\s*$", l)
    if m:
        keys[m.group(1)] = m.group(2)
# Steps: the items at the first "- " indentation under steps:.
si = next((i for i, l in enumerate(job) if re.match(r"^    steps:\s*$", l)), None)
if si is None:
    fail("pth-sim has no steps")
steps, cur = [], None
for l in job[si + 1:]:
    if re.match(r"^      - ", l):
        cur = [l]
        steps.append(cur)
    elif cur is not None and (not l.strip() or ind(l) > 6):
        cur.append(l)
if not steps:
    fail("pth-sim has no steps")
first = steps[0]
text = "\n".join(first)
run, inrun = [], False
for l in first:
    if inrun:
        if l.strip() and ind(l) <= 8:
            inrun = False
        else:
            run.append(l[10:])
            continue
    if re.match(r"^        run:\s*\|\s*$", l):
        inrun = True

if mode == "step":
    print("\n".join(run))
    raise SystemExit(0)
cond = keys.get("if", "").strip()
m = re.match(r"^\$\{\{\s*(.*?)\s*\}\}$", cond)
if m:
    cond = m.group(1)
if cond != "github.event_name == 'merge_group'":
    fail("the pth-sim job needs the job-level if: github.event_name == 'merge_group' (got '%s')" % keys.get("if", ""))
# 175, or the MCP-mode stopgap exactly (.github#78; removed with the EC2 pth-test pools, platform-ops 0163).
MCP_TIMEOUT = "${{ inputs.service-name == 'mcp-service' && 230 || 175 }}"
if keys.get("timeout-minutes") not in ("175", MCP_TIMEOUT):
    fail("the pth-sim job needs timeout-minutes: 175 or %s (got '%s')" % (MCP_TIMEOUT, keys.get("timeout-minutes", "")))
if "actions/checkout" in text:
    fail("the first pth-sim step must check checks-ref before any checkout")
if not re.search(r"^\s+CHECKS_REF:\s*\$\{\{\s*inputs\.checks-ref\s*\}\}\s*$", text, re.M):
    fail("the first pth-sim step must take checks-ref through env CHECKS_REF")
if not run:
    fail("the first pth-sim step needs a run: | script")
PY
}
expect_pthsim() {
  local name=$1 want=$2 file=$3 text=${4:-} out code
  out=$(pthsim "$file" check 2>&1); code=$?
  if [ "$code" != "$want" ]; then fail "$name" "exit $code want $want; output: $out"; return; fi
  if [ -n "$text" ] && [[ $out != *"$text"* ]]; then fail "$name" "output lacks '$text': $out"; return; fi
  pass "$name"
}
# tagcheck <name> <want-exit> <checks-ref>: run pth-sim.yml's first step with CHECKS_REF set.
tagcheck() {
  local name=$1 want=$2 script out code
  script=$(pthsim "$ROOT/.github/workflows/pth-sim.yml" step) || { fail "$name" "cannot read the step: $script"; return; }
  out=$(CHECKS_REF=$3 bash -e -c "$script" 2>&1); code=$?
  if [ "$code" != "$want" ]; then fail "$name" "exit $code want $want; output: $out"; return; fi
  if [ "$want" != 0 ] && [[ $out != *"::error::"* ]]; then fail "$name" "no ::error:: in: $out"; return; fi
  pass "$name"
}
expect_pthsim "pth-sim fixture ok" 0 "$FIX/pthsim-good.yml"
expect_pthsim "pth-sim fixture: no job if" 1 "$FIX/pthsim-bad-no-if.yml" "github.event_name == 'merge_group'"
expect_pthsim "pth-sim fixture: checkout before the tag check" 1 "$FIX/pthsim-bad-checkout-first.yml" "before any checkout"
expect_pthsim "pth-sim fixture: timeout not 175" 1 "$FIX/pthsim-bad-timeout.yml" "timeout-minutes: 175"
expect_pthsim "pth-sim fixture: the exact MCP-mode backstop passes" 0 "$FIX/pthsim-good-mcp-timeout.yml"
expect_pthsim "pth-sim fixture: any other MCP-mode backstop fails" 1 "$FIX/pthsim-bad-mcp-timeout.yml" "timeout-minutes: 175 or"
expect_pthsim "repo pth-sim.yml: queue-only, tag-checked" 0 "$ROOT/.github/workflows/pth-sim.yml"
tagcheck "pth-sim tag check: v2.4.0 passes" 0 v2.4.0
tagcheck "pth-sim tag check: v10.0.12 passes" 0 v10.0.12
tagcheck "pth-sim tag check: a branch is rejected" 1 master
tagcheck "pth-sim tag check: a sha is rejected" 1 3d3c42e5aac5ba805825da76410c181273ba90b1
tagcheck "pth-sim tag check: a pre-release is rejected" 1 v2.4.0-rc.1
tagcheck "pth-sim tag check: empty is rejected" 1 ""
tagcheck "pth-sim tag check: a second line is rejected" 1 $'v2.4.0\nmaster'

# --- java-service-release.yml: the release deploys :master by a forced deployment, only after
# every gate. release_check <file> exits 0 when: the workflow_call inputs are exactly the
# consumer contract (all required strings, plus the optional alarm-prefix-2) and it takes no secrets (no CI App); the job runs in
# environment prod with permissions contents read, id-token write, actions read, pull-requests
# write; and the steps call, in this order, release-is-tip.sh, queue-run-green.sh, release-image.sh (the guard reads
# the running ECS service), ecs-deploy.sh, post-deploy-checks.sh and deploy-comment.sh, and never
# open-deploy-pr.sh (no infrastructure repo), none of those steps with an if: or continue-on-error (each runs only when
# every step before it succeeded). Else 1 naming the problem.
release_check() {
  python3 -I - "$1" <<'PY'
import re, sys

path = sys.argv[1]
base = path.rsplit("/", 1)[-1]
raw = open(path, encoding="utf-8").read().splitlines()
WANT = ["service-name", "role-to-assume", "checks-ref", "ci-workflow", "ecs-cluster", "ecs-service",
        "log-group", "alarm-prefix"]
# Optional inputs (from v3.3.0): each an optional string defaulting to empty, so callers that
# do not pass it are unchanged.
OPTIONAL = ["alarm-prefix-2"]
CHAIN = ["release-is-tip.sh", "queue-run-green.sh", "release-image.sh", "ecs-deploy.sh", "post-deploy-checks.sh",
         "deploy-comment.sh"]
PERMS = {"contents": "read", "id-token": "write", "actions": "read", "pull-requests": "write"}


def ind(l):
    return len(l) - len(l.lstrip(" "))


def fail(msg):
    print("%s: %s" % (base, msg))
    raise SystemExit(1)


def section(lines, header_re, at):
    """Lines under the first line matching header_re at indentation `at`."""
    st = next((i for i, l in enumerate(lines) if ind(l) == at and re.match(header_re, l.strip())), None)
    if st is None:
        return None
    out = []
    for l in lines[st + 1:]:
        if l.strip() and not l.strip().startswith("#") and ind(l) <= at:
            break
        out.append(l)
    return out


code = [l for l in raw if l.strip() and not l.strip().startswith("#")]
wc = section(code, r"^workflow_call:\s*$", 2)
if wc is None:
    fail("no on.workflow_call")
inputs = section(wc, r"^inputs:\s*$", 4) or []
names, blocks = [], {}
for l in inputs:
    m = re.match(r"^([a-z0-9-]+):\s*(.*)$", l.strip())
    if m and ind(l) == 6:
        names.append(m.group(1))
        blocks[m.group(1)] = m.group(2)
    elif names and ind(l) > 6:
        blocks[names[-1]] += " " + l.strip()
if sorted(n for n in names if n not in OPTIONAL) != sorted(WANT):
    fail("inputs must be exactly %s, optionally with %s (got %s)" % (", ".join(WANT), ", ".join(OPTIONAL), ", ".join(names)))
for n in WANT:
    b = blocks[n]
    if not re.search(r"type:\s*string", b) or not re.search(r"required:\s*true", b):
        fail("input %s must be a required string" % n)
for n in (o for o in OPTIONAL if o in blocks):
    b = blocks[n]
    if not re.search(r"type:\s*string", b) or not re.search(r"required:\s*false", b) or not re.search(r"default:\s*''", b):
        fail("input %s must be an optional string with default ''" % n)
if section(wc, r"^secrets:\s*$", 4) is not None:
    fail("the release takes no secrets (no CI App)")
job = section(code, r"^release:\s*$", 2)
if job is None:
    fail("no job release")
keys = {}
for l in job:
    m = re.match(r"^([a-z-]+):\s*(.*?)\s*$", l.strip())
    if m and ind(l) == 4:
        keys[m.group(1)] = m.group(2)
if keys.get("environment") != "prod":
    fail("the release job needs environment: prod (got '%s')" % keys.get("environment", ""))
perms = {}
for l in section(job, r"^permissions:\s*$", 4) or []:
    m = re.match(r"^([a-z-]+):\s*(\S+)", l.strip())
    if m and ind(l) == 6:
        perms[m.group(1)] = m.group(2)
if perms != PERMS:
    fail("the release job's permissions must be %s (got %s)" % (PERMS, perms))
steps, cur = [], None
for l in section(job, r"^steps:\s*$", 4) or []:
    if ind(l) == 6 and l.strip().startswith("- "):
        cur = [l]
        steps.append(cur)
    elif cur is not None:
        cur.append(l)
order = []
for st in steps:
    text = "\n".join(st)
    if "create-github-app-token" in text:
        fail("the release must not mint a CI App token")
    if "open-deploy-pr.sh" in text or "actions/checkout" in text and "inputs.infra-repo" in text:
        fail("the release must not read or write the infrastructure repo (the guard reads the running ECS service)")
    found = [c for c in CHAIN if c in text]
    if not found:
        continue
    if re.search(r"^\s+(- )?(if|continue-on-error):", text, re.M):
        fail("the step calling %s must not have if: or continue-on-error (it runs only when every step before it succeeded)" % found[0])
    order.extend(found)
if order != CHAIN:
    fail("the steps must call %s in this order (got %s)" % (" -> ".join(CHAIN), " -> ".join(order) or "none"))
PY
}
expect_release() {
  local name=$1 want=$2 file=$3 text=${4:-} out code
  out=$(release_check "$file" 2>&1); code=$?
  if [ "$code" != "$want" ]; then fail "$name" "exit $code want $want; output: $out"; return; fi
  if [ -n "$text" ] && [[ $out != *"$text"* ]]; then fail "$name" "output lacks '$text': $out"; return; fi
  pass "$name"
}
expect_release "release fixture: the old deploy-PR release is rejected" 1 "$FIX/release-bad-old.yml" "inputs must be exactly"
expect_release "release fixture: retag before the green gate is rejected" 1 "$FIX/release-bad-order.yml" "in this order"
expect_release "release fixture: deploy step with if: always() is rejected" 1 "$FIX/release-bad-if.yml" "must not have if:"
expect_release "repo java-service-release.yml: gates, then retag, deploy, checks, comment" 0 "$ROOT/.github/workflows/java-service-release.yml"
expect_release "release fixture: a required alarm-prefix-2 is rejected" 1 "$FIX/release-bad-required-prefix2.yml" "alarm-prefix-2 must be an optional string"
if grep -q "^      alarm-prefix-2:" "$ROOT/.github/workflows/java-service-release.yml"; then pass "repo java-service-release.yml: has the optional alarm-prefix-2"; else fail "repo java-service-release.yml: has the optional alarm-prefix-2" "missing"; fi
# The release's "Check the inputs" step, run with valid inputs and a given checks-ref: it MUST
# refuse any checks-ref that is not a release tag vX.Y.Z (as pth-sim.yml does), because the
# job runs the scripts read at checks-ref with the prod deploy role.
release_inputs_step() {
  python3 -I - "$1" <<'PY'
import re, sys
raw = open(sys.argv[1], encoding="utf-8").read().splitlines()
ind = lambda l: len(l) - len(l.lstrip(" "))
st = next((i for i, l in enumerate(raw) if re.match(r"^\s+- name: Check the inputs\s*$", l)), None)
if st is None:
    print("no step 'Check the inputs'"); raise SystemExit(1)
step = [raw[st]]
for l in raw[st + 1:]:
    if l.strip() and ind(l) <= ind(raw[st]):
        break
    step.append(l)
if not re.search(r"^\s+CHECKS_REF:\s*\$\{\{\s*inputs\.checks-ref\s*\}\}\s*$", "\n".join(step), re.M):
    print("the inputs step must take checks-ref through env CHECKS_REF"); raise SystemExit(1)
r = next((i for i, l in enumerate(step) if re.match(r"^\s+run:\s*\|\s*$", l)), None)
if r is None:
    print("the inputs step needs a run: | script"); raise SystemExit(1)
out = []
for l in step[r + 1:]:
    if l.strip() and ind(l) <= ind(step[r]):
        break
    out.append(l[ind(step[r]) + 2:])
print("\n".join(out))
PY
}
# refcheck <name> <want-exit> <checks-ref>
refcheck() {
  local name=$1 want=$2 script out code
  script=$(release_inputs_step "$ROOT/.github/workflows/java-service-release.yml") || { fail "$name" "$script"; return; }
  out=$(env GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/master SERVICE=example-service ROLE=role CI_WORKFLOW=ci.yml \
    ECS_CLUSTER=example-cluster ECS_SERVICE=example-service-prod LOG_GROUP=/example/log-group ALARM_PREFIX=example- \
    "CHECKS_REF=$3" bash -e -c "$script" 2>&1); code=$?
  if [ "$code" != "$want" ]; then fail "$name" "exit $code want $want; output: $out"; return; fi
  if [ "$want" != 0 ] && [[ $out != *"checks-ref"* ]]; then fail "$name" "no checks-ref message in: $out"; return; fi
  pass "$name"
}
refcheck "release inputs: checks-ref v2.6.0 passes" 0 v2.6.0
refcheck "release inputs: checks-ref v10.0.12 passes" 0 v10.0.12
refcheck "release inputs: a branch is rejected" 1 master
refcheck "release inputs: a sha is rejected" 1 3d3c42e5aac5ba805825da76410c181273ba90b1
refcheck "release inputs: a pre-release is rejected" 1 v2.6.0-rc.1
refcheck "release inputs: empty is rejected" 1 ""
refcheck "release inputs: a second line is rejected" 1 $'v2.6.0\nmaster'

# The README's release.yml example passes the new inputs and none of the removed ones.
readme_release=$(python3 -I - "$ROOT/README.md" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
b = [x for x in re.findall(r"^```ya?ml\n(.*?)^```", text, re.S | re.M) if "java-service-release.yml@" in x]
print(b[0] if b else "")
PY
)
for k in ecs-cluster ecs-service log-group alarm-prefix service-name role-to-assume checks-ref ci-workflow; do
  if [[ $readme_release == *"      $k: "* ]]; then pass "README release example passes $k"; else fail "README release example passes $k" "missing"; fi
done
for k in app-id prod-unit app-key infra-repo prod-units-pattern; do
  if [[ $readme_release == *"      $k: "* ]]; then fail "README release example drops $k" "still there"; else pass "README release example drops $k"; fi
done
if [[ $readme_release == *"pull-requests: write"* ]]; then pass "README release example grants pull-requests: write"; else fail "README release example grants pull-requests: write" "missing"; fi
if [[ $readme_release == *"vars.DEPLOY_ROLE_ARN"* ]]; then pass "README release example passes vars.DEPLOY_ROLE_ARN"; else fail "README release example passes vars.DEPLOY_ROLE_ARN" "missing"; fi

exit $status
