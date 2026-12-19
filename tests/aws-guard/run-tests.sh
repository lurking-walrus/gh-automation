#!/usr/bin/env bash
# Self-test for the trigger guard and the output guard in
# .github/workflows/aws.yml.
#
# Runs the guard step's own script (extracted from the workflow by name, so
# the test reads the shipped step and not a copy) with the values GitHub would
# pass, and asserts that only main with push, workflow_dispatch or schedule
# gets through. Then checks the wiring that makes the guard load-bearing: the
# guard job holds no token permissions, the job that asks AWS for credentials
# needs the guard, and no other job may mint an OIDC token.
#
#   tests/aws-guard/run-tests.sh
#
# Needs bash and python3 (PyYAML is installed into a private venv).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
workflow="$repo/.github/workflows/aws.yml"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

python3 -m venv "$work/venv"
"$work/venv/bin/python" -m pip install --quiet --disable-pip-version-check pyyaml
py="$work/venv/bin/python"

guard_name="Refuse anything but main and push, workflow_dispatch or schedule"
"$py" - "$workflow" "$guard_name" "$work/guard.sh" <<'PY'
import sys
import yaml

path, name, out = sys.argv[1:4]
wf = yaml.safe_load(open(path))
for step in wf["jobs"]["guard"]["steps"]:
    if step.get("name") == name:
        open(out, "w").write(step["run"])
        break
else:
    sys.exit(f"no guard step named {name!r} in {path}")
PY

# expect <pass|fail> <ref> <event> <environment>
expect() {
  local want="$1" ref="$2" event="$3" env="$4" got
  if REF="$ref" EVENT="$event" ENVIRONMENT="$env" bash "$work/guard.sh" >"$work/out" 2>&1; then
    got=pass
  else
    got=fail
  fi
  if [ "$got" = "$want" ]; then
    ok "guard $want: ref=$ref event=$event environment=$env"
  else
    bad "guard should $want but did $got: ref=$ref event=$event environment=$env"
    sed 's/^/     /' "$work/out"
  fi
}

for event in push workflow_dispatch schedule; do
  expect pass refs/heads/main "$event" production
done
for ref in refs/heads/feature refs/heads/main-copy refs/pull/12/merge refs/tags/v1 ""; do
  expect fail "$ref" push production
done
for event in pull_request pull_request_target issue_comment workflow_run repository_dispatch merge_group ""; do
  expect fail refs/heads/main "$event" production
done
for env in "" "prod duction" 'prod;id' '$(id)' "prod/../x"; do
  expect fail refs/heads/main push "$env"
done

# Output guard: the Run step's own script, extracted the same way.
"$py" - "$workflow" "$work/run.sh" <<'PY'
import sys
import yaml

path, out = sys.argv[1:3]
wf = yaml.safe_load(open(path))
for step in wf["jobs"]["run"]["steps"]:
    if step.get("name") == "Run":
        open(out, "w").write(step["run"])
        break
else:
    sys.exit(f"no Run step in {path}")
PY

# run_expect <status|fail> <text the output must keep, or -> <command>
# Runs the step as GitHub would and checks its status, that a kept line
# survived, and that no "canary-value" reached the output.
run_expect() {
  local want="$1" keep="$2" cmd="$3" got=0
  AWS_RUN="$cmd" bash "$work/run.sh" >"$work/out" 2>&1 || got=$?
  if [ "$want" = fail ] && [ "$got" -ne 0 ]; then got=fail; fi
  if [ "$got" != "$want" ]; then
    bad "run step: expected status $want, got $got for: $cmd"
    sed 's/^/     /' "$work/out"
    return
  fi
  if grep -q canary-value "$work/out"; then
    bad "run step printed a secret for: $cmd"
    return
  fi
  if [ "$keep" != - ] && ! grep -qF -- "$keep" "$work/out"; then
    bad "run step lost output '$keep' for: $cmd"
    sed 's/^/     /' "$work/out"
    return
  fi
  ok "run step: status $want for: $cmd"
}

run_expect 0 arn:ok 'echo arn:ok'
run_expect 3 before 'echo before; exit 3'
run_expect 1 - 'false; echo never'
run_expect 1 to-stderr 'echo to-stderr >&2; exit 1'
run_expect 0 'variables = (sensitive value)' 'echo "  + variables = (sensitive value)"'
run_expect fail '"Name": "f"' 'printf "{\n  \"Name\": \"f\",\n  \"Variables\": {\n    \"KEY\": \"canary-value\"\n  }\n}\n"'
run_expect fail - 'printf "{\n  \"SecretString\": \"canary-value\"\n}\n"'
run_expect fail - 'printf "{\n  \"Parameter\": {\n    \"Type\": \"SecureString\",\n    \"Value\": \"canary-value\"\n  }\n}\n"'
run_expect fail - 'printf -- "-----BEGIN OPENSSH PRIVATE KEY-----\ncanary-value\n"'

# Wiring: the guard decides before any credential can exist.
if "$py" - "$workflow" >"$work/wiring" 2>&1 <<'PY'
import sys
import yaml

wf = yaml.safe_load(open(sys.argv[1]))
on = wf.get("on", wf.get(True))
problems = []

if set(on) != {"workflow_call"}:
    problems.append(f"aws.yml must only be callable, not triggered: on={sorted(on)}")

jobs = wf["jobs"]
if jobs["guard"].get("permissions") != {}:
    problems.append("the guard job must hold no token permissions")

def needs(job):
    n = job.get("needs", [])
    return [n] if isinstance(n, str) else list(n)

for name, job in jobs.items():
    perms = job.get("permissions") or {}
    steps = job.get("steps", [])
    asks_aws = any("configure-aws-credentials" in (s.get("uses") or "") for s in steps)
    mints = perms.get("id-token") == "write"
    if (asks_aws or mints) and "guard" not in needs(job):
        problems.append(f"job {name!r} can reach AWS or mint a token without needing the guard")
    if asks_aws and not mints:
        problems.append(f"job {name!r} asks AWS for credentials without id-token: write")
    if name == "guard" and (asks_aws or mints):
        problems.append("the guard job must not reach AWS")

top = wf.get("permissions") or {}
if top.get("id-token") == "write":
    problems.append("id-token: write must be granted per job, not workflow-wide")

for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
then
  ok "wiring: callable only, guard has no permissions, the AWS job needs the guard"
else
  bad "wiring"
  sed 's/^/     /' "$work/wiring"
fi

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
