# shellcheck shell=bash
# Sourced by the workflow self-tests. extract_step writes the `run:` script of
# a named step to a file, so a test runs the shipped step and not a copy.
#
#   extract_step <workflow> <job> <step name> <out file>
#
# Needs $work (a scratch directory). PyYAML goes into a private venv there.
extract_step() {
  if [ ! -x "$work/venv/bin/python" ]; then
    python3 -m venv "$work/venv"
    "$work/venv/bin/python" -m pip install --quiet --disable-pip-version-check pyyaml
  fi
  "$work/venv/bin/python" - "$@" <<'PY'
import sys
import yaml

path, job, name, out = sys.argv[1:5]
for step in yaml.safe_load(open(path))["jobs"][job]["steps"]:
    if step.get("name") == name:
        open(out, "w").write(step["run"])
        break
else:
    sys.exit(f"no step named {name!r} in job {job!r} of {path}")
PY
}

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
# expect <pass|fail> <description> <command...>; output is kept in $work/out.
expect() {
  local want="$1" what="$2" got
  shift 2
  if "$@" >"$work/out" 2>&1; then got=pass; else got=fail; fi
  if [ "$got" = "$want" ]; then
    ok "$what"
  else
    bad "$what (expected $want, got $got)"
    sed 's/^/     /' "$work/out"
  fi
}
finish() {
  echo
  echo "$pass passed, $fail failed"
  [ "$fail" -eq 0 ]
}
