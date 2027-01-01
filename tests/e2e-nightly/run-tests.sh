#!/usr/bin/env bash
# Self-test for .github/workflows/e2e-nightly.yml: runs its shipped image check
# and environment steps with a stub @playwright/test, and checks that
# `database: false` drops the database and nothing else.
#
#   tests/e2e-nightly/run-tests.sh
#
# Needs bash, node and python3.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
wf="$repo/.github/workflows/e2e-nightly.yml"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# shellcheck source=../lib/steps.sh
. "$repo/tests/lib/steps.sh"

extract_step "$wf" e2e "Check service-runner-labels" "$work/labels.sh"
extract_step "$wf" e2e "Check the Playwright image matches @playwright/test" "$work/image.sh"
extract_step "$wf" e2e "Set the test environment" "$work/env.sh"

labels() { env LABELS="$1" bash "$work/labels.sh"; }
expect pass "no labels" labels ""
expect pass "a list of labels" labels '["self-hosted","Linux"]'
expect fail "a bare label is refused" labels "self-hosted"
expect fail "an empty list is refused" labels "[]"
expect fail "a list runs-on would ignore is refused" labels '[ "self-hosted" ]'

mkdir -p "$work/app/node_modules/@playwright/test"
echo '{"version":"1.2.3"}' >"$work/app/node_modules/@playwright/test/package.json"
image() { (cd "$work/app" && env IMAGE="$1" bash "$work/image.sh"); }
digest="sha256:$(printf '0%.0s' {1..64})"
expect pass "a matching image" image "mcr.microsoft.com/playwright:v1.2.3-noble@$digest"
expect fail "another version is refused" image "mcr.microsoft.com/playwright:v1.2.4-noble@$digest"
expect fail "an image without a version is refused" image "mcr.microsoft.com/playwright:latest"

environment() {
  : >"$work/env"
  env WITH_DATABASE="$1" EXTRA_ENV="$2" GITHUB_ENV="$work/env" bash "$work/env.sh"
}
has() { if grep -qE -- "$1" "$work/env"; then ok "$2"; else bad "$2"; fi; }
lacks() { if grep -qE -- "$1" "$work/env"; then bad "$2"; else ok "$2"; fi; }
expect pass "environment with a database" environment true $'# a comment\nFOO=bar\nnot a line'
has '^DATABASE_URL=postgresql://' "sets DATABASE_URL"
has '^BETTER_AUTH_SECRET=[0-9a-f]{64}$' "generates an auth secret"
has '^E2E_SERVER=start$' "asks for the built server"
has '^FOO=bar$' "keeps caller lines"
lacks 'comment|not a line' "and drops the rest"
expect pass "environment without a database" environment false ""
lacks '^DATABASE_URL=' "sets no DATABASE_URL"
has '^E2E_SERVER=start$' "still asks for the built server"

expect pass "the database is on by default, and gates the service and migrations" "$work/venv/bin/python" - "$wf" <<'PY'
import sys
import yaml

doc = yaml.safe_load(open(sys.argv[1]))
inputs = doc[True]["workflow_call"]["inputs"]
job = doc["jobs"]["e2e"]
assert inputs["database"]["default"] is True
assert job["name"] == "End-to-end tests"
assert job["services"]["postgres"]["image"] == "${{ inputs.database && 'postgres:17-alpine' || '' }}"
steps = {step.get("name"): step for step in job["steps"]}
assert steps["Apply migrations"]["if"] == "${{ inputs.database }}"
PY

finish
