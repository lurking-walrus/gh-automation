#!/usr/bin/env bash
# Self-test for scripts/deploy-guards/ and .github/workflows/deploy-guards.yml.
# Every guard is run against input it must pass and input it must refuse.
#
#   tests/deploy-guards/run-tests.sh
#
# Needs bash, git and python3.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
scripts="$repo/scripts/deploy-guards"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# shellcheck source=../lib/steps.sh
. "$repo/tests/lib/steps.sh"

# --- the log guard -----------------------------------------------------------
guard="$scripts/guard-deploy-log.sh"

if [ "$("$guard" bash -c 'echo arn:ok')" = "arn:ok" ]; then ok "clean output passes unchanged"; else bad "clean output changed"; fi
status=0
"$guard" bash -c 'exit 3' || status=$?
if [ "$status" -eq 3 ]; then ok "a failing status is kept"; else bad "status 3 became $status"; fi
if [ "$(echo piped | "$guard" cat)" = "piped" ]; then ok "stdin reaches the command"; else bad "stdin lost"; fi

expect fail "a printed fake secret fails the step" "$guard" bash "$here/fixtures/print-fake-secret.sh"
if grep -q fake-secret-canary "$work/out"; then bad "the fake secret reached the log"; else ok "the fake secret is withheld"; fi

for sample in \
  '{\n  "Name": "x",\n  "SecretString": "canary-value"\n}\n' \
  '{\n  "SecretBinary": "canary-value"\n}\n' \
  '{\n  "Parameter": {\n    "Type": "SecureString",\n    "Value": "canary-value"\n  }\n}\n' \
  '-----BEGIN RSA PRIVATE KEY-----\ncanary-value\n'; do
  expect fail "withholds: ${sample%%\\n*}" "$guard" bash -c "printf '%b' '$sample'"
  if grep -q canary-value "$work/out"; then bad "leaked: $sample"; fi
done

# --- the static checks, each against its own scratch repository --------------
# Fixtures are written here rather than committed, so this repository passes
# the checks itself.
new_repo() {
  rm -rf "$work/app"
  git init --quiet "$work/app"
  mkdir -p "$work/app/.github/workflows" "$work/app/scripts"
}
in_app() { (cd "$work/app" && "$@"); }
logs() { new_repo; printf '%s\n' "$1" >"$work/app/scripts/deploy.sh"; git -C "$work/app" add -A; expect "$2" "check-deploy-logs $2: $1" in_app bash "$scripts/check-deploy-logs.sh"; }

logs 'aws lambda update-function-code --function-name f --query FunctionArn --output text' pass
logs 'aws lambda update-function-code --function-name f' fail # deploy-log-ok: fixture
logs 'aws secretsmanager get-secret-value --secret-id x' fail # deploy-log-ok: fixture
logs 'set -x' fail
logs 'printenv' fail
logs 'set -x # deploy-log-ok: fixture' pass

# step <pass|fail> <run line> [extra pattern]
step() {
  new_repo
  printf 'jobs:\n  d:\n    steps:\n      - run: %s\n' "$2" >"$work/app/.github/workflows/deploy.yml"
  expect "$1" "guarded-steps $1: $2 ${3:-}" in_app env EXTRA_DEPLOY_PATTERN="${3:-}" bash "$scripts/check-guarded-steps.sh"
}
step fail 'pnpm sst deploy --stage production'
step fail 'pnpm exec sst secret set Name'
step fail 'pnpm db:deploy'
step pass 'names="$(pnpm sst secret list)"'
step fail './scripts/db-deploy.sh'
step pass './scripts/guard-deploy-log.sh pnpm sst deploy'
step pass '"$GUARD_DEPLOY_LOG" pnpm db:deploy'
step pass 'pnpm build'
step pass 'tofu apply plan.out'
step fail 'tofu apply plan.out' 'tofu[[:space:]]+apply'
step fail 'pnpm sst deploy' 'tofu[[:space:]]+apply'
step fail 'pnpm build' '(unclosed'

# --- destructive migrations --------------------------------------------------
# migration <pass|fail> <sql> <labelled>
migration() {
  rm -rf "$work/origin" "$work/app"
  git init --quiet -b main "$work/origin"
  git -C "$work/origin" -c user.name=t -c user.email=t@example.com commit --quiet --allow-empty -m base
  git clone --quiet "$work/origin" "$work/app"
  git -C "$work/app" checkout --quiet -b change
  mkdir "$work/app/drizzle"
  printf '%s\n' "$2" >"$work/app/drizzle/0001_change.sql"
  git -C "$work/app" add -A
  git -C "$work/app" -c user.name=t -c user.email=t@example.com commit --quiet -m change
  expect "$1" "migrations $1: $2 (labelled: $3)" in_app env BASE_REF=main ALLOWED="$3" MIGRATIONS='drizzle/*.sql' bash "$scripts/check-migrations.sh"
}
migration pass 'CREATE TABLE t (id int);' false
migration fail 'DROP TABLE t;' false
migration fail 'ALTER TABLE t ALTER COLUMN id SET DATA TYPE text;' false
migration pass 'DROP TABLE t;' true

# --- the workflow's own fetch step -------------------------------------------
wf="$repo/.github/workflows/deploy-guards.yml"
for job in deploy-log-secrets destructive-migration; do
  extract_step "$wf" "$job" "Fetch the shared scripts" "$work/fetch-$job.sh"
  expect fail "$job refuses to fetch without a commit SHA" env TOOLING_REPOSITORY=o/r TOOLING_SHA= RUNNER_TEMP="$work" GITHUB_ENV="$work/env" bash "$work/fetch-$job.sh"
  expect fail "$job refuses a branch name" env TOOLING_REPOSITORY=o/r TOOLING_SHA=main RUNNER_TEMP="$work" GITHUB_ENV="$work/env" bash "$work/fetch-$job.sh"
done
if cmp -s "$work/fetch-deploy-log-secrets.sh" "$work/fetch-destructive-migration.sh"; then ok "both jobs fetch the same way"; else bad "the two fetch steps differ"; fi

finish
