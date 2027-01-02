#!/usr/bin/env bash
# Self-test for scripts/deploy-checks/, run by actions/require-deploy-values and
# actions/check-deployed-site. curl and sleep are stand-ins: no network, no wait.
#
#   tests/deploy-checks/run-tests.sh
#
# Needs bash and node.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
scripts="$repo/scripts/deploy-checks"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# shellcheck source=../lib/steps.sh
. "$repo/tests/lib/steps.sh"

said() { if grep -qF -- "$1" "$work/out"; then ok "says: $1"; else bad "does not say: $1"; fi; }
silent() { if grep -qF -- "$1" "$work/out"; then bad "says: $1"; else ok "does not say: $1"; fi; }

# --- required values ---------------------------------------------------------
# values <names> [NAME=value ...]
values() {
  local names="$1"
  shift
  env -i PATH="$PATH" RDV_NAMES="$names" "$@" "$scripts/require-deploy-values.sh"
}
all=(ROLE=canary-role TOKEN=canary-token _ID2=canary-id)
expect pass "every value present, names on several lines" values $'ROLE TOKEN\n  _ID2\n' "${all[@]}"
silent canary
for missing in ROLE TOKEN _ID2; do
  one_empty=()
  for pair in "${all[@]}"; do
    case "$pair" in "$missing="*) one_empty+=("$missing=") ;; *) one_empty+=("$pair") ;; esac
  done
  expect fail "$missing empty" values "ROLE TOKEN _ID2" "${one_empty[@]}"
  said "title=Missing deploy credential::$missing is empty"
  silent canary
  [ "$(grep -c '::error' "$work/out")" = 1 ] || bad "$missing: expected one error line"
done
expect fail "unset values" values "ROLE TOKEN _ID2"
if [ "$(grep -c 'title=Missing deploy credential::' "$work/out")" = 3 ]; then ok "one line per missing name"; else bad "not one line per missing name"; fi
for names in "" "   " $'\n'; do
  expect fail "an empty list is refused" values "$names" "${all[@]}"
  said "title=No deploy values named"
done
# shellcheck disable=SC2016 # one entry is shell syntax on purpose
for entry in 'canary-value' 'role' '2ROLE' 'ROLE,TOKEN' 'A[$(touch${IFS}pwned)]' '*'; do
  expect fail "a bad name is refused: $entry" values "ROLE $entry" "${all[@]}"
  said "Entry 2 of the names input"
  silent "$entry"
  silent canary
done

# --- the deployed site -------------------------------------------------------
mkdir "$work/bin"
# The url is the last argument, the body file follows -o. FAKE is what this
# stand-in does with them; $n counts the requests.
cat >"$work/bin/curl" <<'SH'
#!/usr/bin/env bash
while [ $# -gt 1 ]; do [ "$1" = -o ] && out="$2"; shift; done
url="$1"
echo "$url" >>"$CURL_LOG"
n="$(grep -c . "$CURL_LOG")"
page() { echo '<script src="/_next/static/chunks/a.js"></script>' >"$out"; }
eval "$FAKE"
SH
cat >"$work/bin/sleep" <<'SH'
#!/usr/bin/env bash
echo "$1" >>"$SLEEP_LOG"
SH
chmod +x "$work/bin/curl" "$work/bin/sleep"

new_job() {
  rm -rf "$work/job"
  mkdir -p "$work/job/.sst"
  : >"$work/job/output"
  : >"$work/job/curl.log"
  : >"$work/job/sleep.log"
}
# site <curl behaviour> [SITE_URL]: run in the directory new_job made.
site() {
  (cd "$work/job" && env PATH="$work/bin:$PATH" RUNNER_TEMP="$work/job" GITHUB_OUTPUT="$work/job/output" \
    CURL_LOG="$work/job/curl.log" SLEEP_LOG="$work/job/sleep.log" FAKE="$1" SITE_URL="${2:-}" \
    "$scripts/check-deployed-site.sh")
}
from_log() { printf '  other: x\n  url: %s\n' "$1" >"$work/job/sst-deploy.txt"; }
output_is() { if [ "$(cat "$work/job/output")" = "url=$1" ]; then ok "output url=$1"; else bad "output is '$(cat "$work/job/output")', not url=$1"; fi; }
asked() { if grep -qxF "$1" "$work/job/curl.log"; then ok "asked $1"; else bad "never asked $1"; fi; }
waits() { if [ "$(tr '\n' ' ' <"$work/job/sleep.log")" = "$1" ]; then ok "waits: ${1:-none}"; else bad "waited '$(tr '\n' ' ' <"$work/job/sleep.log")', not '$1'"; fi; }
five="20 20 20 20 20 "

good="page; printf '200 000'"
new_job; from_log https://log.test/
expect pass "page and asset answer 200, url from the deploy log" site "$good"
output_is https://log.test
asked https://log.test/
asked https://log.test/_next/static/chunks/a.js
waits ""

new_job; from_log https://log.test; echo '{"url":"https://outputs.test/"}' >"$work/job/.sst/outputs.json"
expect pass ".sst/outputs.json comes before the deploy log" site "$good"
output_is https://outputs.test

new_job; from_log https://log.test; echo '{"url":"https://outputs.test"}' >"$work/job/.sst/outputs.json"
expect pass "the url input comes before both" site "$good" https://input.test/
output_is https://input.test

new_job; from_log https://old.test; printf '  url: https://new.test\n' >>"$work/job/sst-deploy.txt"; echo 'not json' >"$work/job/.sst/outputs.json"
expect pass "unreadable outputs.json: the last url in the log" site "$good"
output_is https://new.test

for log in "no file" "no url line"; do
  new_job
  [ "$log" = "no file" ] || echo 'Complete' >"$work/job/sst-deploy.txt"
  expect fail "no url found ($log)" site "$good"
  said "reported no url output"
  [ ! -s "$work/job/curl.log" ] || bad "a request was made without a url"
done
for bad_url in '-K/etc/x' 'https://a.test b' $'https://a.test\nextra=1'; do
  new_job
  expect fail "not a single http url" site "$good" "$bad_url"
  [ ! -s "$work/job/output" ] && [ ! -s "$work/job/curl.log" ] || bad "a bad url was used"
done

# failed <title>: six attempts, five waits, then the one error.
failed() {
  said "attempt 6:"
  said "title=$1"
  waits "$five"
}
new_job; from_log https://site.test
expect fail "a page that references no asset" site "echo '<p>hi</p>' >\"\$out\"; printf '200 000'"
said "no static asset referenced answered none"
failed "Health check failed"

new_job; from_log https://site.test
expect fail "an asset that fails" site "case \"\$url\" in *.js) printf '403 000' ;; *) $good ;; esac"
failed "Health check failed"

new_job; from_log https://site.test
expect fail "a page that is not 2xx" site "page; printf '500 000'"
failed "Health check failed"

# The first answer has the asset; later ones write nothing. A page left over
# from an earlier attempt must not count.
new_job; from_log https://site.test
expect fail "the page is removed between attempts" site "case \"\$url\" in *.js) printf '404 000' ;; *) [ \"\$n\" = 1 ] && page; printf '200 000' ;; esac"
said "attempt 2: https://site.test/ answered 200; no static asset referenced"
failed "Health check failed"

new_job; from_log https://site.test
expect pass "recovery on a later attempt" site "if [ \"\$n\" -le 2 ]; then printf '503 000'; else $good; fi"
said "attempt 3:"
silent "attempt 4:"
silent "::error"
waits "20 20 "

# 000: no proxy and no answer. 503: a proxy that could not reach the site.
for connect in 000 503; do
  new_job; from_log https://site.test
  expect fail "the site is down (CONNECT $connect)" site "printf '000 $connect'; exit 56"
  failed "Health check failed"
  silent "Health check not run"
done

for connect in 403 407; do
  new_job; from_log https://site.test
  expect fail "a proxy refuses everything ($connect)" site "printf '000 $connect'; exit 56"
  said "proxy answered $connect"
  failed "Health check not run"
  silent "Health check failed"
done

for when in '-eq 1' '-gt 1'; do
  new_job; from_log https://site.test
  expect fail "a proxy refuses only some requests (request $when)" site "if [ \"\$n\" $when ]; then printf '000 403'; exit 56; else printf '502 200'; fi"
  failed "Health check failed"
  silent "Health check not run"
done

finish
