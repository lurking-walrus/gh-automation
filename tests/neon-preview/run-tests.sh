#!/usr/bin/env bash
# Self-test for the migrate and cleanup steps of
# .github/workflows/neon-preview.yml, with pnpm and curl replaced by stubs, so
# no Neon project is touched.
#
#   tests/neon-preview/run-tests.sh
#
# Needs bash, jq and python3.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
wf="$repo/.github/workflows/neon-preview.yml"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# shellcheck source=../lib/steps.sh
. "$repo/tests/lib/steps.sh"

extract_step "$wf" branch "Apply migrations to the preview branch" "$work/migrate.sh"
extract_step "$wf" cleanup "Delete the Neon branch if it exists" "$work/cleanup.sh"

mkdir "$work/bin" "$work/prisma"
cat >"$work/bin/pnpm" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$CALLS"
SH
cat >"$work/bin/curl" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$CALLS"
case "$*" in
  *"-X DELETE"*) ;;
  *) echo "$BRANCHES" ;;
esac
SH
chmod +x "$work/bin/pnpm" "$work/bin/curl"
export PATH="$work/bin:$PATH" CALLS="$work/calls"

# migrate <orm> <url>
migrate() { : >"$CALLS"; env ORM="$1" DATABASE_URL="$2" PRISMA_DIR="$work/prisma" VERIFY=true bash "$work/migrate.sh"; }
calls() { if [ "$(cat "$CALLS")" = "$1" ]; then ok "$2"; else bad "$2: $(cat "$CALLS")"; fi; }

expect pass "drizzle migrates" migrate drizzle postgresql://x
calls "exec drizzle-kit migrate" "with drizzle-kit"
expect pass "prisma migrates" migrate prisma postgresql://x
calls $'exec prisma migrate deploy\nexec prisma migrate status' "with prisma, then verifies"
expect fail "an empty DATABASE_URL is refused" migrate drizzle ""
calls "" "nothing ran"
expect fail "an unknown orm is refused" migrate knex postgresql://x

cleanup() { : >"$CALLS"; env NEON_API_KEY=fake PROJECT_ID=p BRANCH_NAME=preview/pr-1 BRANCHES="$1" bash "$work/cleanup.sh"; }
expect pass "cleanup deletes the PR's branch" cleanup '{"branches":[{"id":"br-10","name":"preview/pr-10"},{"id":"br-1","name":"preview/pr-1"}]}'
if grep -q -- '-X DELETE .*/branches/br-1$' "$CALLS"; then ok "by exact name"; else bad "wrong delete: $(cat "$CALLS")"; fi
expect pass "cleanup passes when there is no branch" cleanup '{"branches":[{"id":"br-10","name":"preview/pr-10"}]}'
if grep -q -- '-X DELETE' "$CALLS"; then bad "deleted something"; else ok "and deletes nothing"; fi
expect fail "cleanup fails on an unreadable answer" cleanup 'not json'

finish
