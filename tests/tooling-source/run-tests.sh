#!/usr/bin/env bash
# Self-test: the reusable workflows find their own tooling without naming an
# owner, so a fork of this repository runs unedited.
#
# Extracts the shipped "tooling" step from lockfile-guard.yml,
# dependabot-auto-merge.yml and license-check.yml and runs it with a stub
# `git` that records which repository and ref it fetches. Then checks that no
# workflow or scripts/rollout.sh needs an owner literal outside comments.
#
#   tests/tooling-source/run-tests.sh
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
pass=0; fail=0

py=python3
if ! python3 -c 'import yaml' >/dev/null 2>&1; then
  python3 -m venv "$work/venv"
  "$work/venv/bin/python" -m pip install --quiet --disable-pip-version-check pyyaml
  py="$work/venv/bin/python"
fi

# extract <workflow> <job> -> $work/<workflow>.sh (the step with id: tooling)
extract() {
  "$py" - "$repo/.github/workflows/$1" "$2" "$work/$1.sh" <<'PY'
import sys, yaml
path, job, out = sys.argv[1:4]
for step in yaml.safe_load(open(path))["jobs"][job]["steps"]:
    if step.get("id") == "tooling":
        open(out, "w").write(step["run"])
        break
else:
    sys.exit(f"no tooling step in {path} job {job}")
PY
}
extract lockfile-guard.yml integrity
extract dependabot-auto-merge.yml merge
extract license-check.yml check

# Stub git: `fetch` records "<url> <ref>", `checkout` lays down both tools.
mkdir -p "$work/bin"
cat > "$work/bin/git" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = init ]; then mkdir -p "${@: -1}"; exit 0; fi
dir="$2"; shift 2
case "$1" in
  fetch) echo "${*: -2}" > "$FETCHED" ;;
  checkout)
    mkdir -p "$dir/scripts/lockfile-check" "$dir/scripts/license-check"
    printf '#!/bin/sh\n' > "$dir/scripts/lockfile-check/lockfile-check.sh"
    chmod +x "$dir/scripts/lockfile-check/lockfile-check.sh"
    : > "$dir/scripts/license-check/license_check.py" ;;
  rev-parse) echo 0000000000000000000000000000000000000000 ;;
esac
STUB
chmod +x "$work/bin/git"

# case <name> <workflow> <expected "url ref"> [VAR=value ...]
# Runs in a fresh caller checkout whose workflow file is $work/caller/.github/workflows/caller.yml.
case_() {
  local name="$1" wf="$2" want="$3"; shift 3
  local d="$work/case"; rm -rf "$d"; mkdir -p "$d/.github/workflows" "$work/temp"
  cp "$work/caller.yml" "$d/.github/workflows/caller.yml"
  local got
  if got="$(cd "$d" && env -i PATH="$work/bin:$PATH" HOME="$HOME" FETCHED="$work/fetched" \
      RUNNER_TEMP="$work/temp" GITHUB_ENV="$work/env" GITHUB_REPOSITORY=caller-org/app \
      GITHUB_SERVER_URL=https://github.com \
      CALLER_WORKFLOW_REF="caller-org/app/.github/workflows/caller.yml@refs/heads/main" \
      TOOLING_REF= TOOLING_REPOSITORY= "$@" bash "$work/$wf.sh" >/dev/null 2>&1 && cat "$work/fetched")" \
     && [ "$got" = "$want" ]; then
    echo "ok    $wf: $name"; pass=$((pass + 1))
  else
    echo "FAIL  $wf: $name (want '$want', got '${got:-<error>}')"; fail=$((fail + 1))
  fi
}

for wf in lockfile-guard.yml dependabot-auto-merge.yml license-check.yml; do
  printf 'jobs:\n  x:\n    uses: some-fork/gh-tools/.github/workflows/%s@0123abc # v1\n' "$wf" > "$work/caller.yml"
  case_ "a fork's pin names the repository and ref" "$wf" "https://github.com/some-fork/gh-tools.git 0123abc"
  case_ "explicit inputs win" "$wf" "https://github.com/other/repo.git v9" TOOLING_REPOSITORY=other/repo TOOLING_REF=v9
  case_ "server URL is honoured" "$wf" "https://ghe.example.com/some-fork/gh-tools.git 0123abc" GITHUB_SERVER_URL=https://ghe.example.com
  printf 'jobs:\n  x:\n    uses: Lurking-Walrus/gh-automation/.github/workflows/%s@v1\n' "$wf" > "$work/caller.yml"
  case_ "an existing caller's pin keeps working" "$wf" "https://github.com/Lurking-Walrus/gh-automation.git v1"
  printf 'jobs:\n  x:\n    uses: ./.github/workflows/%s\n' "$wf" > "$work/caller.yml"
  case_ "a local ./ call uses the caller's own repository" "$wf" "https://github.com/caller-org/app.git v1"
done

# No owner literal is needed for behaviour: outside comments, nothing names one.
lit="$("$py" - "$repo" <<'PY'
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])
files = [root / ".github/workflows" / f for f in ("auto-merge.yml", "dependabot-auto-merge.yml", "lockfile-guard.yml", "license-check.yml")]
files.append(root / "scripts/rollout.sh")
for f in files:
    for n, line in enumerate(f.read_text().splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        if re.search(r"kornsour|lurking-walrus", line, re.I):
            print(f"{f.relative_to(root)}:{n}: {line.strip()}")
PY
)"
if [ -z "$lit" ]; then
  echo "ok    no owner literal outside comments"; pass=$((pass + 1))
else
  echo "FAIL  owner literal outside comments:"; echo "$lit"; fail=$((fail + 1))
fi

echo "== $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
