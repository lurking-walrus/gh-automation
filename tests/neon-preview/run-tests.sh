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

extract_step "$wf" branch "Set the branch expiry" "$work/expiry.sh"
extract_step "$wf" branch "Check the pull request and the branch" "$work/guard.sh"
extract_step "$wf" branch "Apply migrations to the preview branch" "$work/migrate.sh"
extract_step "$wf" cleanup "Delete the Neon branch if it exists" "$work/cleanup.sh"

mkdir "$work/bin" "$work/prisma"
cat >"$work/bin/pnpm" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$CALLS"
SH
cat >"$work/bin/date" <<'SH'
#!/usr/bin/env bash
echo 2030-01-01T00:00:00Z
SH
cat >"$work/bin/curl" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$CALLS"
case "$*" in
  *"-X DELETE"*) ;;
  */pulls/*) echo "{\"state\":\"$PR_STATE\"}" ;;
  *) echo "$BRANCHES" ;;
esac
SH
chmod +x "$work/bin/pnpm" "$work/bin/curl" "$work/bin/date"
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

cleanup() { : >"$CALLS"; env NEON_API_KEY="${KEY-fake}" ACTOR="${ACTOR-someone}" PROJECT_ID=p PR_NUMBER="${NUMBER-1}" BRANCHES="$1" bash "$work/cleanup.sh"; }
nothing_deleted() { if grep -q -- '-X DELETE' "$CALLS"; then bad "deleted something"; else ok "and deletes nothing"; fi; }
expect pass "cleanup deletes the PR's branch" cleanup '{"branches":[{"id":"br-10","name":"preview/pr-10"},{"id":"br-1","name":"preview/pr-1"}]}'
if grep -q -- '-X DELETE .*/branches/br-1$' "$CALLS"; then ok "by exact name"; else bad "wrong delete: $(cat "$CALLS")"; fi
expect pass "cleanup passes when there is no branch" cleanup '{"branches":[{"id":"br-10","name":"preview/pr-10"}]}'
nothing_deleted
expect fail "cleanup fails on an unreadable answer" cleanup 'not json'
for flag in default primary protected; do
  expect fail "cleanup refuses a $flag branch" cleanup "{\"branches\":[{\"id\":\"br-1\",\"name\":\"preview/pr-1\",\"$flag\":true}]}"
  nothing_deleted
done
NUMBER="" expect fail "cleanup refuses to run without a PR number" cleanup '{"branches":[{"id":"br","name":"preview/pr-"}]}'
nothing_deleted
KEY="" expect fail "cleanup fails without a key" cleanup '{"branches":[]}'
KEY="" ACTOR="dependabot[bot]" expect pass "except on a Dependabot run, which never gets one" cleanup '{"branches":[]}'

# guard <branches> [PR state] [PR number]
guard() {
  : >"$CALLS"
  : >"$work/output"
  env NEON_API_KEY=fake GH_TOKEN=fake API_URL=https://api.example REPOSITORY=o/r PROJECT_ID=p \
    BRANCHES="$1" PR_STATE="${2-open}" PR_NUMBER="${3-1}" GITHUB_OUTPUT="$work/output" bash "$work/guard.sh"
}
go() { if [ "$(cat "$work/output")" = "go=$1" ]; then ok "$2"; else bad "$2: $(cat "$work/output")"; fi; }
expect pass "an open PR with no branch yet goes ahead" guard '{"branches":[]}'
go true "and creates one"
expect pass "an open PR reuses its own branch" guard '{"branches":[{"id":"br-1","name":"preview/pr-1"}]}'
go true "and migrates it"
expect pass "a run for a closed PR passes" guard '{"branches":[]}' closed
go false "but creates nothing"
for flag in default primary protected; do
  expect fail "a $flag branch is never migrated" guard "{\"branches\":[{\"id\":\"br-1\",\"name\":\"preview/pr-1\",\"$flag\":true}]}"
done
expect fail "no PR number is refused" guard '{"branches":[]}' open ""

expiry() { env DAYS="$1" GITHUB_ENV="$work/env" bash "$work/expiry.sh"; }
expect pass "14 days of life is accepted" expiry 14
for days in 0 31 -1 1.5 ""; do
  expect fail "an expiry of '$days' days is refused" expiry "$days"
done

# The parts no step holds: when the jobs run, and that they never overlap.
"$work/venv/bin/python" - "$wf" >"$work/shape" <<'PY'
import sys, yaml
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
groups = [j.get("concurrency", {}) for j in (jobs["branch"], jobs["cleanup"])]
checks = {
    "both jobs share one concurrency group per PR": groups[0] == groups[1]
    and "pull_request.number" in groups[0].get("group", "") and groups[0].get("cancel-in-progress") is False,
    "both run only on pull_request events": all("github.event_name == 'pull_request'" in j["if"] for j in jobs.values()),
    "cleanup runs whoever closed the PR": "github.actor" not in jobs["cleanup"]["if"],
    "cleanup holds no repository permission": jobs["cleanup"].get("permissions") == {},
}
for name, held in checks.items():
    print("ok" if held else "FAIL", name, sep="\t")
PY
while IFS=$'\t' read -r result name; do
  if [ "$result" = ok ]; then ok "$name"; else bad "$name"; fi
done <"$work/shape"

finish
