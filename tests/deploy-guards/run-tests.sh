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

# This repository runs the check on itself, so no line here spells a Lambda call out.
aws_lambda='aws lambda'
logs "$aws_lambda update-function-code --function-name f --query FunctionArn --output text" pass
logs "$aws_lambda update-function-code --function-name f" fail
logs 'aws secretsmanager get-secret-value --secret-id x' fail # deploy-log-ok: fixture
logs 'set -x' fail
logs 'printenv' fail
logs 'set -x # deploy-log-ok: fixture' pass

# The Lambda rule wants a --query that leaves the environment out, or stdout sent away.
lambda="$aws_lambda update-function-configuration --function-name f"
logs "$lambda --output text" fail # deploy-log-ok: fixture
logs "$lambda --query Environment" fail # deploy-log-ok: fixture
logs "$lambda --query 'Environment.Variables' --output text" fail # deploy-log-ok: fixture
logs "$lambda --query @" fail # deploy-log-ok: fixture
logs "$lambda --query '*'" fail # deploy-log-ok: fixture
logs "$lambda --query \"\$QUERY\"" fail # deploy-log-ok: fixture
logs "$lambda --query FunctionArn --query Environment" fail # deploy-log-ok: fixture
logs "$lambda 2>/dev/null" fail # deploy-log-ok: fixture
logs "$lambda --query LastUpdateStatus --output text" pass
logs "$lambda --query '{arn: FunctionArn, layers: Layers[*].Arn}'" pass # deploy-log-ok: fixture
logs "$lambda >/dev/null" pass # deploy-log-ok: fixture
logs "$lambda > /dev/null 2>&1" pass # deploy-log-ok: fixture
logs "$lambda &>/dev/null" pass # deploy-log-ok: fixture
logs "Q='{arn: FunctionArn}'"$'\n'"$lambda --query \"\$Q\"" pass # deploy-log-ok: fixture
logs "Q='Environment'"$'\n'"$lambda --query \"\$Q\"" fail # deploy-log-ok: fixture
logs "Q='FunctionArn'"$'\n'"[ -z \"\$X\" ] || Q=\$X"$'\n'"$lambda --query \"\$Q\"" fail # deploy-log-ok: fixture
logs "$aws_lambda create-function --function-name f --output text" fail

# at <pass|fail> <path> <content>: the same checks on a file anywhere.
at() { new_repo; mkdir -p "$(dirname "$work/app/$2")"; printf '%s\n' "$3" >"$work/app/$2"; git -C "$work/app" add -A; expect "$1" "check-deploy-logs $1: $2: $3" in_app bash "$scripts/check-deploy-logs.sh"; }
call="$aws_lambda update-function-configuration --function-name f"
for path in Makefile ops/Makefile deploy.mk .github/actions/deploy/action.yml .github/scripts/deploy .github/NOTES.md scripts/deploy.mjs scripts/release.test.sh; do
  at fail "$path" "	$call"
done
at pass Makefile "# $call"
at pass scripts/deploy.mjs "// $call"
at fail scripts/deploy.sh "*) $call ;;"
at fail .github/actions/deploy/action.yml '      run: set -x'
at pass .github/NOTES.md 'Never run printenv or set -x in a workflow.' # deploy-log-ok: fixture

# A marker does not excuse a Lambda call that prints the environment.
logs "$lambda # deploy-log-ok: fixture" fail # deploy-log-ok: fixture
# A multi-line array ends at its closing parenthesis, wherever on the line that is.
logs $'x=(\n  a b)\n'"$lambda" fail # deploy-log-ok: fixture
logs $'x=(\n  a "$(date)")\n'"$lambda" fail # deploy-log-ok: fixture
logs $'x=(\n  a b)  # note\nset -x' fail
logs $'x=(\n  $(date)\n  ")"\n  b)\nprintenv' fail
logs $'x=(\n  a b\n'"$lambda" fail # deploy-log-ok: fixture
# Another command's --query inside an array does not narrow this one.
logs $'x=(\n  '"$lambda"$'\n  aws s3 ls --query Name\n)' fail # deploy-log-ok: fixture
logs $'x=(\n  $('"$lambda"$')\n  $(aws s3 ls --query Name)\n)' fail # deploy-log-ok: fixture
logs $'x=(\n  "'"$lambda"$'"\n  "aws s3 ls --query Name"\n)' fail # deploy-log-ok: fixture
logs $'x=(\n  '"$lambda"$'\n  # --query FunctionArn\n)' fail # deploy-log-ok: fixture
# One command's arguments spread over an array still count together.
logs $'x=(\n  '"$lambda"$'\n  --zip-file "fileb://$(pwd)/a.zip"\n  --query FunctionArn\n)' pass # deploy-log-ok: fixture
logs $'x=(\n  lambda update-function-code\n  --function-name "$f"\n  --query FunctionArn)\n"${AWS[@]}" "${x[@]}"' pass # deploy-log-ok: fixture
# JavaScript: code after a block comment is still code.
at fail .github/x.mjs "/* note */ run('$call')" # deploy-log-ok: fixture
at fail scripts/deploy.mjs "  /* a */ /* b */ run('$call')" # deploy-log-ok: fixture
at pass .github/x.mjs "/* $call */" # deploy-log-ok: fixture
at pass .github/x.mjs "/* note */ // $call" # deploy-log-ok: fixture
at pass .github/x.mjs "/* $call"
at pass .github/x.mjs " * $call"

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
  [ -z "${MIGRATION_NAME:-}" ] || mv "$work/app/drizzle/0001_change.sql" "$work/app/drizzle/$MIGRATION_NAME"
  git -C "$work/app" add -A
  git -C "$work/app" -c user.name=t -c user.email=t@example.com commit --quiet -m change
  expect "$1" "migrations $1: $2 (labelled: $3)" in_app env BASE_REF=main ALLOWED="$3" MIGRATIONS='drizzle/*.sql' bash "$scripts/check-migrations.sh"
}
migration pass 'CREATE TABLE t (id int);' false
migration fail 'DROP TABLE t;' false
migration fail 'ALTER TABLE t ALTER COLUMN id SET DATA TYPE text;' false
migration pass 'DROP TABLE t;' true

# Comments hide their own text and nothing else.
migration pass '-- DROP TABLE t' false
migration pass '/* DROP TABLE t; /* nested */ TRUNCATE t; */ SELECT 1;' false
migration pass $'CREATE TABLE t (id int); -- it\'s safe to DROP TABLE later\n--> statement-breakpoint' false
migration fail "SELECT '--'; DROP TABLE t;" false
migration fail "SELECT '/*'; DROP TABLE t; SELECT '*/';" false
migration fail 'SELECT 1 AS "--"; DROP TABLE t;' false
migration fail 'SELECT 1 AS "/*"; DROP TABLE t; SELECT 2 AS "*/";' false
migration fail "SELECT E'it\\'s --'; DROP TABLE t;" false
migration fail $'DROP\n-- why\nTABLE t;' false
migration fail 'DROP/* why */TABLE t;' false
migration fail $'ALTER TABLE t\n  ALTER COLUMN\n  "b c"\n  TYPE int;' false
migration fail 'ALTER TABLE t ALTER COLUMN "b c" SET DATA TYPE int;' false
migration fail 'ALTER TABLE t ALTER b TYPE int;' false
migration fail 'ALTER TABLE t ALTER COLUMN id TYPE bigint;' false
# DROP without the COLUMN keyword.
migration fail 'ALTER TABLE t DROP "b";' false
migration fail 'ALTER TABLE t DROP b;' false
migration fail 'ALTER TABLE IF EXISTS ONLY public."my table" DROP IF EXISTS "my column" CASCADE;' false
migration fail $'ALTER TABLE t\n  ADD COLUMN c numeric(10, 2),\n  DROP b;' false
migration fail 'ALTER TABLE t DROP identity;' false
migration pass 'ALTER TABLE t DROP CONSTRAINT "t_b_fk";' false
migration pass 'ALTER TABLE t ALTER COLUMN b DROP DEFAULT, ALTER COLUMN c DROP NOT NULL, ALTER d DROP IDENTITY IF EXISTS;' false
migration pass 'ALTER TABLE "t" ADD CONSTRAINT "f" FOREIGN KEY ("a") REFERENCES "public"."u"("id") ON DELETE cascade ON UPDATE no action;' false
migration pass 'DROP INDEX "i"; ALTER TYPE mood ADD VALUE '"'"'ok'"'"';' false
# SQL that runs from inside a string or a dollar-quoted body.
migration fail "DO \$\$ BEGIN EXECUTE 'DROP TABLE t'; END \$\$;" false
migration fail "DO \$\$ BEGIN EXECUTE 'ALTER TABLE t DROP \"b\"'; END \$\$;" false
migration fail 'DO $body$ BEGIN ALTER TABLE t DROP b; END $body$;' false
migration pass $'DO $$ BEGIN\n  -- DROP TABLE t\n  NULL;\nEND $$;' false
migration pass "INSERT INTO t VALUES ('it''s \"quoted', \$1);" false
migration fail "SELECT 'a \" DROP TABLE t \"';" false
# What cannot be read is refused.
migration fail "SELECT 'open;" false
migration fail 'SELECT "open;' false
migration fail 'SELECT 1; /* open' false
migration fail 'DO $$ BEGIN NULL;' false
migration fail 'SELECT (1;' false
migration fail 'SELECT 1);' false
migration pass "SELECT 'open;" true
printf 'SELECT 1;\0\n' >"$work/nul.sql"
expect fail "the scanner refuses a file that is not text" python3 -I "$scripts/sql-destructive.py" "$work/nul.sql"
printf 'SELECT \377;\n' >"$work/latin.sql"
expect fail "the scanner refuses a file that is not UTF-8" python3 -I "$scripts/sql-destructive.py" "$work/latin.sql"
expect fail "the scanner refuses a missing file" python3 -I "$scripts/sql-destructive.py" "$work/none.sql"

MIGRATION_NAME='0001_cafÃ© change.sql' migration fail 'DROP TABLE t;' false

# --- the workflow's own fetch step -------------------------------------------
wf="$repo/.github/workflows/deploy-guards.yml"
for job in deploy-log-secrets destructive-migration; do
  extract_step "$wf" "$job" "Fetch the shared scripts" "$work/fetch-$job.sh"
  expect fail "$job refuses to fetch without a commit SHA" env TOOLING_REPOSITORY=o/r TOOLING_SHA= RUNNER_TEMP="$work" GITHUB_ENV="$work/env" bash "$work/fetch-$job.sh"
  expect fail "$job refuses a branch name" env TOOLING_REPOSITORY=o/r TOOLING_SHA=main RUNNER_TEMP="$work" GITHUB_ENV="$work/env" bash "$work/fetch-$job.sh"
done
if cmp -s "$work/fetch-deploy-log-secrets.sh" "$work/fetch-destructive-migration.sh"; then ok "both jobs fetch the same way"; else bad "the two fetch steps differ"; fi

finish
