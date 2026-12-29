#!/usr/bin/env bash
# Self-test for actions/deploy-guards, actions/check-migrations and
# actions/secret-scan: runs each action's own steps and proves every guard
# fails on a planted bad example, and fails rather than check nothing.
#
#   tests/guard-actions/run-tests.sh
#
# Needs bash, git and python3, plus Linux or an installed gitleaks.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# shellcheck source=../lib/steps.sh
. "$repo/tests/lib/steps.sh"

# extract <action> <step name> <out file>
extract() {
  extract_step "$repo/.github/workflows/secret-scan.yml" gitleaks "Run gitleaks" /dev/null
  "$work/venv/bin/python" - "$repo/actions/$1/action.yml" "$2" "$3" <<'PY'
import sys
import yaml

path, name, out = sys.argv[1:4]
for step in yaml.safe_load(open(path))["runs"]["steps"]:
    if step.get("name") == name:
        open(out, "w").write(step["run"])
        break
else:
    sys.exit(f"no step named {name!r} in {path}")
PY
}
extract deploy-guards "Refuse to check nothing" "$work/present.sh"
extract deploy-guards "Check scripts and workflows for calls that print secrets" "$work/logs.sh"
extract deploy-guards "Run every deploy step through the log guard" "$work/steps.sh"
extract check-migrations "Refuse to check nothing" "$work/event.sh"
extract check-migrations "Reject destructive SQL in new migrations without the label" "$work/migrations.sh"
extract secret-scan "Install gitleaks" "$work/install.sh"
extract secret-scan "Run gitleaks" "$work/scan.sh"

git_c() { git -C "$work/app" -c user.name=t -c user.email=t@example.com "$@"; }
commit() { git_c add -A && git_c commit --quiet -m "$1"; }
new_app() {
  rm -rf "$work/app"
  git init --quiet -b main "$work/app"
  mkdir -p "$work/app/.github/workflows" "$work/app/scripts"
}
deploy_workflow() { printf 'jobs:\n  d:\n    steps:\n      - run: %s\n' "$1" >"$work/app/.github/workflows/deploy.yml"; }
# guards [extra pattern]: the deploy-guards steps, in order, stopping at a failure.
guards() {
  (cd "$work/app" && export SCRIPTS="$repo/scripts/deploy-guards" EXTRA_DEPLOY_PATTERN="${1:-}" &&
    bash "$work/present.sh" && bash "$work/logs.sh" && bash "$work/steps.sh")
}

new_app
commit_nothing() { git_c commit --quiet --allow-empty -m empty; }
commit_nothing
expect fail "no workflow checked out: refused, not passed" guards

new_app; deploy_workflow 'pnpm build'; commit good
expect pass "a harmless workflow passes" guards
new_app; deploy_workflow '"$GUARD_DEPLOY_LOG" pnpm sst deploy'; commit good
expect pass "a guarded deploy passes" guards
new_app; deploy_workflow 'pnpm sst deploy --stage production'; commit bad
expect fail "an unguarded deploy fails" guards
new_app; deploy_workflow 'tofu apply plan.out'; commit bad
expect fail "an unguarded command of the repository's own fails" guards 'tofu[[:space:]]+apply'
new_app; deploy_workflow 'pnpm build'; printf 'set -x\n' >"$work/app/scripts/release.sh"; commit bad
expect fail "a script with shell tracing fails" guards

# --- migrations --------------------------------------------------------------
event() { env EVENT="$1" MIGRATIONS="$2" bash "$work/event.sh"; }
expect pass "a pull request with a path is checked" event pull_request 'drizzle/*.sql'
expect fail "a push is refused, not passed" event push 'drizzle/*.sql'
expect fail "an empty path is refused, not passed" event pull_request ''

migration() {
  rm -rf "$work/origin"
  git init --quiet -b main "$work/origin"
  git -C "$work/origin" -c user.name=t -c user.email=t@example.com commit --quiet --allow-empty -m base
  rm -rf "$work/app" && git clone --quiet "$work/origin" "$work/app"
  git_c checkout --quiet -b change
  mkdir "$work/app/drizzle"
  printf '%s\n' "$1" >"$work/app/drizzle/0001.sql"
  commit change
  (cd "$work/app" && env SCRIPTS="$repo/scripts/deploy-guards" BASE_REF=main ALLOWED=false MIGRATIONS='drizzle/*.sql' bash "$work/migrations.sh")
}
expect pass "an additive migration passes" migration 'CREATE TABLE t (id int);'
expect fail "a planted DROP TABLE fails" migration 'DROP TABLE t;'

# --- secret scan -------------------------------------------------------------
# The action installs exactly what the reusable workflow installs.
extract_step "$repo/.github/workflows/secret-scan.yml" gitleaks "Install gitleaks" "$work/install-workflow.sh"
if cmp -s "$work/install.sh" "$work/install-workflow.sh"; then ok "same install as secret-scan.yml"; else bad "the install steps differ"; fi
pin() { "$work/venv/bin/python" -c 'import sys, yaml
a = yaml.safe_load(open(sys.argv[1])); w = yaml.safe_load(open(sys.argv[2]))[True]["workflow_call"]["inputs"]
env = next(s["env"] for s in a["runs"]["steps"] if s.get("name") == "Install gitleaks")
assert env["GITLEAKS_VERSION"] == w["gitleaks-version"]["default"]
assert env["GITLEAKS_SHA256_X64"] == w["gitleaks-sha256-x64"]["default"]
assert env["GITLEAKS_SHA256_ARM64"] == w["gitleaks-sha256-arm64"]["default"]
print(env[sys.argv[3]])' "$repo/actions/secret-scan/action.yml" "$repo/.github/workflows/secret-scan.yml" "$1"; }
expect pass "same gitleaks pins as secret-scan.yml" pin GITLEAKS_VERSION

if [ "$(uname -s)" = Linux ]; then
  env RUNNER_TEMP="$work" GITHUB_PATH="$work/path" GITLEAKS_VERSION="$(pin GITLEAKS_VERSION)" \
    GITLEAKS_SHA256_X64="$(pin GITLEAKS_SHA256_X64)" GITLEAKS_SHA256_ARM64="$(pin GITLEAKS_SHA256_ARM64)" \
    bash "$work/install.sh"
  export PATH="$work/gitleaks:$PATH"
fi
command -v gitleaks >/dev/null || { echo "gitleaks is not installed"; exit 1; }

# scan <all branches>
scan() { (cd "$work/app" && env RUNNER_TEMP="$work" CONFIG_PATH= ALL_BRANCHES="$1" bash "$work/scan.sh"); }
# Built at run time, so no secret-shaped string is committed here.
token="ghp_$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 36 || true)"

new_app; echo clean >"$work/app/README.md"; commit clean
expect pass "a clean repository passes" scan true
expect fail "an unknown all-branches value is refused" scan yes
git_c checkout --quiet -b other
printf 'GITHUB_TOKEN=%s\n' "$token" >"$work/app/config.env"; commit leak
git_c checkout --quiet main
expect fail "a secret on another branch fails by default" scan true
if grep -qF "$token" "$work/out" "$work/gitleaks-report.json"; then bad "the secret is not redacted"; else ok "the secret is redacted"; fi
expect pass "all-branches false looks at HEAD only" scan false
git_c merge --quiet other
git_c rm --quiet config.env; commit removed
expect fail "a removed secret still fails" scan false

git clone --quiet --depth 1 "file://$work/app" "$work/shallow"
rm -rf "$work/app" && mv "$work/shallow" "$work/app"
expect fail "a shallow clone is refused, not passed" scan true

finish
