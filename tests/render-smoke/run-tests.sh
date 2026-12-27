#!/usr/bin/env bash
# Self-test for the checks inside .github/workflows/render-smoke.yml. The
# self-test workflow also calls the whole reusable workflow on fixture/.
#
#   tests/render-smoke/run-tests.sh
#
# Needs bash, node and python3.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
wf="$repo/.github/workflows/render-smoke.yml"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# shellcheck source=../lib/steps.sh
. "$repo/tests/lib/steps.sh"

extract_step "$wf" render-smoke "Export placeholder settings" "$work/env.sh"
extract_step "$wf" render-smoke "Build (production)" "$work/build.sh"
extract_step "$wf" render-smoke "Render smoke" "$work/smoke.sh"

settings() { env SETTINGS="$1" GITHUB_ENV="$work/github-env" bash "$work/env.sh"; }
expect pass "NAME=value lines are exported" settings $'A=1\n\nB_2=two words'
if [ "$(cat "$work/github-env")" = $'A=1\nB_2=two words' ]; then ok "exactly those lines"; else bad "unexpected settings"; fi
expect fail "a line that is not NAME=value is refused" settings 'A<<EOF'

cp -R "$here/fixture" "$work/app"
rm -rf "$work/app/out"
smoke() { (cd "$work/app" && env SMOKE_COMMAND="node smoke.mjs" bash "$work/smoke.sh"); }
build() { (cd "$work/app" && env BUILD_COMMAND="$1" NEXT_PUBLIC_APP_URL="$2" bash "$work/build.sh"); }
expect fail "the smoke fails without a build" smoke
expect fail "a failing build fails the step" build "false; true" x
expect pass "the fixture builds" build "node build.mjs" http://localhost:3000
expect pass "the smoke passes on a good page" smoke
build "node build.mjs" blank
expect fail "the smoke fails on a blank page" smoke

finish
