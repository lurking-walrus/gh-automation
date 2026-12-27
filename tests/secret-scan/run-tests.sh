#!/usr/bin/env bash
# Self-test for .github/workflows/secret-scan.yml: runs the workflow's own
# install and scan steps, and proves the scan fails on a planted secret, in
# current files and in old history.
#
#   tests/secret-scan/run-tests.sh
#
# Needs bash, git and python3, plus Linux or an installed gitleaks.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
wf="$repo/.github/workflows/secret-scan.yml"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# shellcheck source=../lib/steps.sh
. "$repo/tests/lib/steps.sh"

extract_step "$wf" gitleaks "Install gitleaks" "$work/install.sh"
extract_step "$wf" gitleaks "Run gitleaks" "$work/scan.sh"

default() { "$work/venv/bin/python" -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))[True]["workflow_call"]["inputs"][sys.argv[2]]["default"])' "$wf" "$1"; }

if [ "$(uname -s)" = Linux ]; then
  install() {
    env RUNNER_TEMP="$work" GITHUB_PATH="$work/path" GITLEAKS_VERSION="$(default gitleaks-version)" \
      GITLEAKS_SHA256_X64="$1" GITLEAKS_SHA256_ARM64="$1" bash "$work/install.sh"
  }
  expect fail "a wrong checksum stops the install" install 0000000000000000000000000000000000000000000000000000000000000000
  rm -rf "$work/gitleaks"
  case "$(uname -m)" in x86_64 | amd64) sum="$(default gitleaks-sha256-x64)" ;; *) sum="$(default gitleaks-sha256-arm64)" ;; esac
  expect pass "the pinned gitleaks installs" install "$sum"
  export PATH="$work/gitleaks:$PATH"
fi
command -v gitleaks >/dev/null || { echo "gitleaks is not installed"; exit 1; }

# scan <full history>
scan() { (cd "$work/app" && env RUNNER_TEMP="$work" CONFIG_PATH= FULL_HISTORY="$1" bash "$work/scan.sh"); }
commit() { git -C "$work/app" add -A && git -C "$work/app" -c user.name=t -c user.email=t@example.com commit --quiet -m "$1"; }

git init --quiet -b main "$work/app"
echo "nothing to see" >"$work/app/README.md"
commit clean
expect pass "a clean repository passes" scan true

# Built at run time, so no secret-shaped string is committed here.
token="ghp_$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 36 || true)"
printf 'GITHUB_TOKEN=%s\n' "$token" >"$work/app/config.env"
commit leak
expect fail "a planted secret fails the history scan" scan true
if grep -qF "$token" "$work/out" "$work/gitleaks-report.json"; then bad "the secret is not redacted"; else ok "the secret is redacted"; fi
expect fail "a planted secret fails the current-files scan" scan false

rm "$work/app/config.env"
commit removed
expect fail "a removed secret still fails the history scan" scan true
expect pass "a removed secret passes the current-files scan" scan false

finish
