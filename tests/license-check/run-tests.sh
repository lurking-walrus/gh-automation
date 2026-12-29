#!/usr/bin/env bash
# shellcheck disable=SC2015
# Self-test for .github/workflows/license-check.yml and
# scripts/license-check/license_check.py.
#
# Runs the shipped script against pnpm `licenses list` output built here: each
# policy row, SPDX expressions, exceptions (good, stale, malformed, added in a
# PR) and odd pnpm output. Then runs the workflow's own steps (extracted by
# step id) against a fixture pnpm project whose dependencies are local
# directories, so no registry is needed: a GPL and an unlicensed transitive
# dependency must fail, a dev-only AGPL one must not count, and an exceptions
# file must clear them. A fixture workspace (also with a hoisted linker) must
# have every package's dependencies checked, and a listing that leaves a
# lockfile package out must fail. Last, it checks the workflow's wiring. Testing the
# shipped files, not a copy, is the point.
#
#   tests/license-check/run-tests.sh
#
# Needs python3, plus pnpm for the fixture project. A missing pnpm SKIPs those
# cases locally; set REQUIRE_ALL=1 (CI does) to fail instead.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
workflow="$repo/.github/workflows/license-check.yml"
check="$repo/scripts/license-check/license_check.py"
fixtures="$here/fixtures"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

pass=0; fail=0; skip=0

# --- bootstrap: PyYAML to read the workflow ---------------------------------
if python3 -c 'import yaml' >/dev/null 2>&1; then
  py=python3
else
  python3 -m venv "$work/tools-venv"
  "$work/tools-venv/bin/python" -m pip install --quiet --disable-pip-version-check pyyaml
  py="$work/tools-venv/bin/python"
fi

# extract <step-id>: writes the step's `run` body to $work/step-<id>.sh
extract() {
  "$py" - "$workflow" "$1" "$work/step-$1.sh" <<'PY'
import sys
import yaml

path, step_id, out = sys.argv[1:4]
wf = yaml.safe_load(open(path))
for step in wf["jobs"]["check"]["steps"]:
    if step.get("id") == step_id:
        open(out, "w").write(step["run"])
        break
else:
    sys.exit(f"no step with id {step_id!r} in {path}")
PY
}
for id in detect pnpm-deps list classify; do extract "$id"; done

ok() { pass=$((pass + 1)); printf 'ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL  %s\n' "$1"; [ -z "${2:-}" ] || sed 's/^/        | /' "$2"; }

need() { # need <tool> ; returns 1 (and counts a skip) when absent
  if command -v "$1" >/dev/null 2>&1; then return 0; fi
  if [ "${REQUIRE_ALL:-}" = 1 ]; then
    echo "FAIL  required tool '$1' is not installed"; fail=$((fail + 1))
  else
    echo "skip  $1 not installed (set REQUIRE_ALL=1 to make this fatal)"; skip=$((skip + 1))
  fi
  return 1
}

# pnpm_json <file> <license|name@version>...: writes pnpm 10 `licenses list
# --json` output. An argument without `|` is a bare license for the next ones.
pnpm_json() {
  local out="$1"; shift
  python3 - "$out" "$@" <<'PY'
import json
import sys

out, *specs = sys.argv[1:]
data = {}
for spec in specs:
    lic, pkg = spec.split("|", 1)
    name, _, version = pkg.rpartition("@")
    if not name:  # unversioned, e.g. "@scope/x" has no version
        name, version = pkg, None
    entry = next((e for e in data.setdefault(lic or "Unknown", []) if e["name"] == name), None)
    if entry is None:
        entry = {"name": name, "versions": [], "paths": [f"/x/{name}"], "license": lic or "Unknown"}
        data[lic or "Unknown"].append(entry)
    entry["versions"].append(version)
json.dump(data, open(out, "w"), indent=2)
PY
}

# lc <expect rc> <name> <script args...>: runs the script, asserts its exit status.
# Output and summary are left in $work/out.log and $work/summary.md.
lc() {
  local want="$1" name="$2" rc=0; shift 2
  : >"$work/summary.md"
  python3 -I "$check" --summary "$work/summary.md" "$@" >"$work/out.log" 2>&1 || rc=$?
  if [ "$rc" -eq "$want" ]; then ok "$name"; else bad "$name (exit $rc, want $want)" "$work/out.log"; fi
}
# has <name> <file> <fixed string>
has() { if grep -qF -- "$3" "$2"; then ok "$1"; else bad "$1 (no '$3')" "$2"; fi; }
hasnt() { if grep -qF -- "$3" "$2"; then bad "$1 (found '$3')" "$2"; else ok "$1"; fi; }

j="$work/licenses.json"

echo "== policy rows =="
pnpm_json "$j" "MIT|a@1.0.0" "Apache-2.0|b@2.0.0" "BSD-2-Clause|c@1.0.0" "BSD-3-Clause|d@1.0.0" \
  "ISC|e@1.0.0" "0BSD|f@1.0.0" "Zlib|g@1.0.0" "Python-2.0|h@1.0.0" "Unlicense|i@1.0.0" "CC0-1.0|k@1.0.0" \
  "BlueOak-1.0.0|minimatch@11.0.10"
lc 0 "every allowed license passes" --pnpm-json "$j"
has "summary counts eleven allowed" "$work/summary.md" "| Allowed | 11 | pass |"

pnpm_json "$j" "MIT|a@1.0.0" "MPL-2.0|lightningcss@1.33.0" "LGPL-2.1|l21@1.0.0" "LGPL-3.0-or-later|sharp-libvips@1.3.4" \
  "EPL-2.0|epl@1.0.0" "CC-BY-4.0|caniuse-lite@1.0.30001826"
lc 0 "review-first licenses pass" --pnpm-json "$j"
has "review-first rows are listed in the summary" "$work/summary.md" "| lightningcss | 1.33.0 | MPL-2.0 |"
has "LGPL-3.0-or-later is the LGPL-3.0 review row" "$work/summary.md" "| sharp-libvips | 1.3.4 | LGPL-3.0-or-later |"
has "CC-BY-4.0 carries the content-only note" "$work/summary.md" "Content only"
has "summary counts five review-first" "$work/summary.md" "| Review first | 5 |"

for lic in GPL-2.0 GPL-2.0-only GPL-2.0+ GPL-3.0-or-later AGPL-3.0 AGPL-3.0-only SSPL-1.0 BUSL-1.1 \
           Unknown UNLICENSED BSL-1.0 CC-BY-NC-4.0 LGPL-2.0 "SEE LICENSE IN LICENSE.md"; do
  pnpm_json "$j" "MIT|a@1.0.0" "$lic|x@9.9.9"
  lc 1 "owner sign-off: '$lic' fails" --pnpm-json "$j"
done
pnpm_json "$j" "GPL-3.0-only|copyleft@4.5.6" "MIT|a@1.0.0"
lc 1 "a failure is reported" --pnpm-json "$j"
has "the failure names package, version and license" "$work/out.log" "copyleft@4.5.6 is licensed GPL-3.0-only"
has "the failure is an error annotation" "$work/out.log" "::error title=Dependency license needs owner sign-off::"
has "the summary lists the failure" "$work/summary.md" "| copyleft | 4.5.6 | GPL-3.0-only |"
has "the summary says it fails" "$work/summary.md" "| Owner sign-off required | 1 | **fails** |"
has "the summary says how to clear it" "$work/summary.md" "Only the owner adds an exception."
pnpm_json "$j" "BSL-1.0|boost-ish@1.0.0"
lc 1 "a license the policy does not name fails" --pnpm-json "$j"
has "...and says it is treated as unknown" "$work/out.log" "treated as unknown"

echo "== allowed by name under its own terms =="
sdk="SEE LICENSE IN README.md"
pnpm_json "$j" "$sdk|@anthropic-ai/claude-agent-sdk@0.3.283" "$sdk|@anthropic-ai/claude-agent-sdk-linux-x64@0.3.283" "MIT|a@1.0.0"
lc 0 "the Claude Agent SDK and its platform package pass under their own terms" --pnpm-json "$j"
has "...counted as allowed" "$work/summary.md" "| Allowed | 3 | pass |"
has "...and logged with the reason" "$work/out.log" "allowed  @anthropic-ai/claude-agent-sdk@0.3.283"
pnpm_json "$j" "GPL-3.0-only|@anthropic-ai/claude-agent-sdk@9.9.9"
lc 1 "the SDK under a different license is judged by the table" --pnpm-json "$j"
pnpm_json "$j" "Unknown|@anthropic-ai/claude-agent-sdk@0.3.283" "Unknown|@anthropic-ai/claude-agent-sdk-linux-x64@0.3.283"
lc 0 "the SDK as pnpm reports it (Unknown) passes" --pnpm-json "$j"
pnpm_json "$j" "Unknown|some-other-pkg@1.0.0"
lc 1 "another package reported Unknown still fails" --pnpm-json "$j"
pnpm_json "$j" "$sdk|@anthropic-ai/claude-agent-sdk-evil/x@1.0.0" "$sdk|@anthropic-ai/sdk-other@1.0.0" "$sdk|claude-agent-sdk@1.0.0"
lc 1 "other packages with custom terms still fail" --pnpm-json "$j"

echo "== report-only =="
pnpm_json "$j" "GPL-3.0-only|copyleft@4.5.6" "MPL-2.0|lightningcss@1.33.0" "MIT|a@1.0.0"
lc 0 "report-only: a dependency that needs sign-off does not fail" --pnpm-json "$j" --report-only
has "report-only: the finding is still annotated" "$work/out.log" \
  "::warning title=Dependency license needs owner sign-off (report-only)::copyleft@4.5.6 is licensed GPL-3.0-only"
hasnt "report-only: ...as a warning, not an error" "$work/out.log" "::error"
has "report-only: the summary still lists it" "$work/summary.md" "| copyleft | 4.5.6 | GPL-3.0-only |"
has "report-only: the summary says it would fail" "$work/summary.md" "| Owner sign-off required | 1 | **would fail** (report-only) |"
has "report-only: review first is still listed" "$work/summary.md" "| lightningcss | 1.33.0 | MPL-2.0 |"
lc 1 "without report-only the same input fails" --pnpm-json "$j"
printf '{"exceptions":[{"package":"x","license":"MIT","date":"2026-12-08","reason":"r"}]}\n' >"$work/bad.json"
lc 2 "report-only: a malformed exceptions file still fails" --pnpm-json "$j" --exceptions "$work/bad.json" --report-only
pnpm_json "$j" "MIT|a@1.0.0"
lc 0 "report-only: a clean project passes" --pnpm-json "$j" --report-only
has "report-only: ...and says pass" "$work/summary.md" "| Owner sign-off required | 0 | pass |"

echo "== SPDX expressions =="
expr_case() { # expr_case <expect rc> <license>
  pnpm_json "$j" "$2|x@1.0.0"
  lc "$1" "expression '$2' -> exit $1" --pnpm-json "$j"
}
expr_case 0 "(BSD-3-Clause OR GPL-2.0)"
expr_case 0 "(MIT OR Apache-2.0)"
expr_case 0 "(AFL-2.1 OR BSD-3-Clause)"
expr_case 0 "(MIT OR CC0-1.0)"
expr_case 0 "MIT or Apache-2.0"
expr_case 0 "Apache-2.0 WITH LLVM-exception"
expr_case 0 "(MIT AND Zlib)"
expr_case 0 "Apache 2.0"
expr_case 0 "mit"
expr_case 1 "(MIT AND GPL-3.0)"
expr_case 1 "GPL-2.0-only WITH Classpath-exception-2.0"
expr_case 1 "MIT WITH Made-Up-Exception"
expr_case 1 "Apache-2.0 WITH Commons-Clause"
expr_case 1 "(MIT OR"
expr_case 1 "MIT OR"
expr_case 1 "MIT/Apache-2.0"
pnpm_json "$j" "(MPL-2.0 OR GPL-2.0)|x@1.0.0"
lc 0 "(MPL-2.0 OR GPL-2.0) is review first" --pnpm-json "$j"
has "...and listed for review" "$work/summary.md" "| Review first | 1 |"
pnpm_json "$j" "(MIT AND MPL-2.0)|x@1.0.0"
lc 0 "(MIT AND MPL-2.0) is review first" --pnpm-json "$j"
has "...and listed for review" "$work/summary.md" "| Review first | 1 |"

echo "== exceptions =="
pnpm_json "$j" "MIT|a@1.0.0" "GPL-3.0-only|copyleft@4.5.6" "Unknown|@scope/sdk@0.3.2"
ex="$work/exceptions.json"
cat >"$ex" <<'JSON'
{
  "exceptions": [
    {"package": "copyleft", "license": "GPL-3.0-only", "approved_by": "test-owner",
     "date": "2026-12-08", "reason": "fixture"},
    {"package": "@scope/sdk", "version": "0.3.2", "license": "Unknown", "approved_by": "test-owner",
     "date": "2026-12-08", "reason": "fixture"}
  ]
}
JSON
lc 0 "owner-approved exceptions clear the failures" --pnpm-json "$j" --exceptions "$ex"
has "exceptions are listed with who approved them" "$work/summary.md" "| copyleft | 4.5.6 | GPL-3.0-only | test-owner | 2026-12-08 | fixture |"
has "scoped package with a version-pinned exception" "$work/summary.md" "| @scope/sdk | 0.3.2 | Unknown | test-owner |"
lc 1 "without the exceptions file the same input fails" --pnpm-json "$j" --exceptions "$work/missing.json"

pnpm_json "$j" "GPL-3.0-only|copyleft@5.0.0" "Unknown|@scope/sdk@0.3.3"
lc 1 "a version-pinned exception does not cover another version" --pnpm-json "$j" --exceptions "$ex"
has "...and names the uncovered one" "$work/out.log" "@scope/sdk@0.3.3"
hasnt "...but the unpinned exception still covers a new version" "$work/out.log" "copyleft@5.0.0 is licensed"

pnpm_json "$j" "AGPL-3.0-only|copyleft@4.5.6"
lc 1 "an exception for the old license does not cover a license change" --pnpm-json "$j" --exceptions "$ex"
has "...and the stale exceptions are named" "$work/out.log" "::warning title=Unused license exception::"

malformed() { # malformed <name> <json>
  printf '%s\n' "$2" >"$work/bad.json"
  lc 2 "malformed exceptions: $1" --pnpm-json "$j" --exceptions "$work/bad.json"
}
malformed "missing approved_by" '{"exceptions":[{"package":"x","license":"MIT","date":"2026-12-08","reason":"r"}]}'
malformed "empty reason" '{"exceptions":[{"package":"x","license":"MIT","approved_by":"o","date":"2026-12-08","reason":""}]}'
malformed "bad date" '{"exceptions":[{"package":"x","license":"MIT","approved_by":"o","date":"8 Dec 2026","reason":"r"}]}'
malformed "impossible date" '{"exceptions":[{"package":"x","license":"MIT","approved_by":"o","date":"2026-02-30","reason":"r"}]}'
malformed "misspelt key" '{"exceptions":[{"package":"x","license":"MIT","aproved_by":"o","date":"2026-12-08","reason":"r"}]}'
malformed "not a list" '{"exceptions":{"package":"x"}}'
malformed "not JSON" '{"exceptions": ['

pnpm_json "$j" "GPL-3.0-only|copyleft@4.5.6" "Unknown|@scope/sdk@0.3.2"
base="$work/base.json"
printf '{"exceptions":[{"package": "copyleft", "license": "GPL-3.0-only", "approved_by": "test-owner", "date": "2026-12-08", "reason": "fixture"}]}\n' >"$base"
lc 0 "exceptions compared with the base branch" --pnpm-json "$j" --exceptions "$ex" --base-exceptions "$base"
has "an entry new in this PR is flagged" "$work/out.log" "::warning title=License exception added in this PR::@scope/sdk"
hasnt "an entry already on the base is not" "$work/out.log" "added in this PR::copyleft"
has "...and the summary names it" "$work/summary.md" "Exceptions added or changed in this PR"
printf '{"exceptions": []}\n' >"$base"
lc 0 "no exceptions file on the base: every entry is new" --pnpm-json "$j" --exceptions "$ex" --base-exceptions "$base"
has "...both flagged" "$work/out.log" "added in this PR::copyleft"

echo "== pnpm output =="
printf 'No licenses in packages found\n' >"$j"
lc 0 "a project with no dependencies passes" --pnpm-json "$j"
has "...and says it checked zero" "$work/summary.md" "Checked 0 package versions"
printf 'WARN something\n{"MIT": []}\n' >"$j"
lc 2 "output that is not JSON is an input error, not a pass" --pnpm-json "$j"
printf '[1, 2]\n' >"$j"
lc 2 "JSON of the wrong shape is an input error" --pnpm-json "$j"
printf '{"GPL-3.0": [{"name": "old", "version": "1.0.0", "path": "/x", "license": "GPL-3.0"}]}\n' >"$j"
lc 1 "pnpm 8 shape (version, not versions) is read" --pnpm-json "$j"
has "...with its version" "$work/out.log" "old@1.0.0"
printf '{"MIT": [{"name": "local", "versions": [null], "license": "MIT"}], "GPL-3.0-only": [{"name": "loc2", "versions": [null], "license": "GPL-3.0-only"}]}\n' >"$j"
lc 1 "a local (file:) dependency with no version is read" --pnpm-json "$j"
has "...and named without a version" "$work/out.log" "loc2 is licensed GPL-3.0-only"
printf '{"MPL-2.0":[{"name":"evil\\n::add-mask::x%%","versions":["1"],"license":"MPL-2.0"}],"GPL-2.0":[{"name":"evil\\n::set-env","versions":["1"],"license":"GPL-2.0"}]}\n' >"$j"
lc 1 "a hostile package name" --pnpm-json "$j"
if grep -qE '^::(set-env|add-mask)' "$work/out.log"; then bad "...cannot start a workflow command line" "$work/out.log"; else ok "...cannot start a workflow command line"; fi
has "...is escaped in the annotation" "$work/out.log" "evil%0A::set-env"

echo "== the listing is complete =="
# lockfile <body>: writes a lockfileVersion 9 pnpm-lock.yaml to $lock.
lock="$work/pnpm-lock.yaml"
lockfile() { printf "lockfileVersion: '9.0'\n%s\n" "$1" >"$lock"; }
cov() { # cov <expect rc> <name> [extra args]: checks $j against $lock on linux/x64/glibc
  local want="$1" name="$2"; shift 2
  lc "$want" "$name" --pnpm-json "$j" --lockfile "$lock" --platform linux/x64/glibc "$@"
}

lockfile "$(cat <<'YAML'
importers:

  .:
    dependencies:
      root-dep:
        specifier: ^1.0.0
        version: 1.0.0
    devDependencies:
      dev-only:
        specifier: ^1.0.0
        version: 1.0.0

  packages/web:
    dependencies:
      '@scope/peered':
        specifier: ^2.0.0
        version: 2.0.0(root-dep@1.0.0)
      alias:
        specifier: npm:real-name@^3.0.0
        version: real-name@3.0.0
      lib:
        specifier: workspace:*
        version: link:../lib
      injected:
        specifier: workspace:*
        version: file:packages/lib
    optionalDependencies:
      mac-only:
        specifier: ^1.0.0
        version: 1.0.0

  packages/lib:
    dependencies:
      twice:
        specifier: ^1.0.0
        version: 1.0.0

packages:

  '@scope/peered@2.0.0':
    resolution: {integrity: x}

  mac-only@1.0.0:
    resolution: {integrity: x}
    os: [darwin]

  linux-musl@1.0.0:
    resolution: {integrity: x}
    os: [linux]
    libc: [musl]

  linux-gnu@1.0.0:
    resolution: {integrity: x}
    cpu: [x64]
    os: [linux]
    libc: [glibc]

  not-windows@1.0.0:
    resolution: {integrity: x}
    os: ['!win32']

snapshots:

  '@scope/peered@2.0.0(root-dep@1.0.0)':
    dependencies:
      root-dep: 1.0.0
      twice: 2.0.0
    optionalDependencies:
      linux-musl: 1.0.0
      linux-gnu: 1.0.0
      not-windows: 1.0.0

  dev-only@1.0.0: {}

  injected@file:packages/lib:
    dependencies:
      twice: 1.0.0

  linux-gnu@1.0.0:
    optional: true

  linux-musl@1.0.0:
    dependencies:
      under-musl: 1.0.0
    optional: true

  mac-only@1.0.0:
    optional: true

  not-windows@1.0.0:
    optional: true

  real-name@3.0.0: {}

  root-dep@1.0.0: {}

  twice@1.0.0: {}

  twice@2.0.0: {}

  under-musl@1.0.0:
    optional: true
YAML
)"
all=("MIT|root-dep@1.0.0" "MIT|@scope/peered@2.0.0" "MIT|real-name@3.0.0" "MIT|twice@1.0.0" "MIT|twice@2.0.0"
  "MIT|linux-gnu@1.0.0" "MIT|not-windows@1.0.0")
pnpm_json "$j" "${all[@]}"
cov 0 "every production package for this platform is listed: pass"
has "...and says how many it compared" "$work/out.log" "all 7 production packages"
# without <name@version>: the listing above with that one left out
without() { local keep=() s; for s in "${all[@]}"; do [ "$s" = "MIT|$1" ] || keep+=("$s"); done; pnpm_json "$j" "${keep[@]}"; }
for p in root-dep@1.0.0 @scope/peered@2.0.0 real-name@3.0.0 twice@1.0.0 linux-gnu@1.0.0 not-windows@1.0.0; do
  without "$p"
  cov 2 "a listing without $p is incomplete"
  has "...and names it" "$work/out.log" "$p"
done
without twice@2.0.0
cov 2 "incomplete fails in report-only too" --report-only
has "...as an error" "$work/out.log" "::error title=License check incomplete::"
has "...and the summary says so" "$work/summary.md" "Incomplete"
printf 'No licenses in packages found\n' >"$j"
cov 2 "an empty listing for a project with dependencies is incomplete"

lockfile "$(printf "importers:\n\n  .:\n    dependencies:\n      local:\n        specifier: file:vendor/local\n        version: file:vendor/local\n\npackages:\n\n  local@file:vendor/local:\n    resolution: {directory: vendor/local, type: directory}\n\nsnapshots:\n\n  local@file:vendor/local: {}")"
pnpm_json "$j" "MIT|local@file:vendor/local"
cov 0 "a local dependency is matched by name (pnpm 12 reports its path as the version)"

printf -- "---\nlockfileVersion: '9.0'\n\nimporters:\n\n  .:\n    configDependencies: {}\n    packageManagerDependencies:\n      pnpm:\n        specifier: 12.0.0\n        version: 12.0.0\n\nsnapshots:\n\n  pnpm@12.0.0: {}\n\n---\nlockfileVersion: '9.0'\n\nimporters:\n\n  .:\n    dependencies:\n      a:\n        specifier: 1.0.0\n        version: 1.0.0\n\nsnapshots:\n\n  a@1.0.0: {}\n" >"$lock"
pnpm_json "$j" "MIT|a@1.0.0"
cov 0 "the package manager's own lockfile document is not a dependency"
pnpm_json "$j" "MIT|b@1.0.0"
cov 2 "...and the project's document is still compared"

pnpm_json "$j" "MIT|a@1.0.0"
printf "lockfileVersion: '6.0'\n" >"$lock"
cov 2 "a lockfile version it cannot read is not a pass"
lockfile "$(printf "importers:\n\n  .:\n    dependencies:\n      a:\n        specifier: 1.0.0\n        version: 1.0.0")"
cov 2 "a dependency with no snapshot is not a pass"
printf 'not a lockfile\n' >"$lock"
cov 2 "a file that is not a lockfile is not a pass"
rm "$lock"
cov 2 "a missing lockfile is not a pass"

echo "== optional peers =="
lockfile "$(cat <<'YAML'
importers:

  .:
    dependencies:
      host:
        specifier: 1.0.0
        version: 1.0.0(tool@1.0.0)
      uses-shared:
        specifier: 1.0.0
        version: 1.0.0
    devDependencies:
      tool:
        specifier: 1.0.0
        version: 1.0.0

packages:

  host@1.0.0:
    resolution: {integrity: x}
    peerDependencies:
      shared: '*'
      tool: '*'
    peerDependenciesMeta:
      shared:
        optional: true
      tool:
        optional: true

snapshots:

  host@1.0.0(tool@1.0.0):
    optionalDependencies:
      shared: 1.0.0
      tool: 1.0.0

  shared@1.0.0: {}

  tool@1.0.0:
    dependencies:
      under-tool: 1.0.0

  under-tool@1.0.0: {}

  uses-shared@1.0.0:
    dependencies:
      shared: 1.0.0
YAML
)"
pnpm_json "$j" "MIT|host@1.0.0" "MIT|uses-shared@1.0.0" "MIT|shared@1.0.0"
cov 0 "a development tool that is only an optional peer is not a production package"
pnpm_json "$j" "MIT|host@1.0.0" "MIT|uses-shared@1.0.0"
cov 2 "an optional peer that is also a real dependency is still expected"
has "...and named" "$work/out.log" "shared@1.0.0"

echo "== packages the listing drops =="
# pnpm can leave one of two versions of a package out of its listing (seen with
# an npm: alias of the same package). The installed manifest is read instead.
lockfile "$(printf "importers:\n\n  .:\n    dependencies:\n      '@s/a':\n        specifier: 2.0.0\n        version: 2.0.0\n      old:\n        specifier: npm:@s/a@1.0.0\n        version: '@s/a@1.0.0'\n\nsnapshots:\n\n  '@s/a@1.0.0': {}\n\n  '@s/a@2.0.0': {}")"
store="$work/store"
manifest() { # manifest <version> <json>
  local d="$store/@s+a@$1/node_modules/@s/a"; mkdir -p "$d"; printf '%s\n' "$2" >"$d/package.json"
}
pnpm_json "$j" "MIT|@s/a@1.0.0"
manifest 2.0.0 '{"name":"@s/a","version":"2.0.0","license":"GPL-3.0-only"}'
cov 1 "a dropped package is checked from its installed manifest" --modules "$store"
has "...and judged by the table" "$work/out.log" "@s/a@2.0.0 is licensed GPL-3.0-only"
manifest 2.0.0 '{"name":"@s/a","version":"2.0.0","license":"MIT"}'
cov 0 "...and passes when it is allowed" --modules "$store"
has "...counted" "$work/summary.md" "Checked 2 package versions"
manifest 2.0.0 '{"name":"@s/a","version":"2.0.0"}'
cov 1 "a dropped package with no license is unknown" --modules "$store"
manifest 2.0.0 '{"name":"@s/a","version":"9.9.9","license":"MIT"}'
cov 2 "a manifest for another version does not stand in" --modules "$store"
manifest 2.0.0 'not json'
cov 2 "an unreadable manifest does not stand in" --modules "$store"

echo "== installed but not listed =="
# The lockfile comparison leaves out what only an optional peer brings in, so a
# listing without one of those passes it. What the install put on disk is
# compared with the listing too.
lockfile "$(printf "importers:\n\n  .:\n    dependencies:\n      host:\n        specifier: 1.0.0\n        version: 1.0.0\n      lib:\n        specifier: workspace:*\n        version: file:packages/lib\n\n  packages/lib: {}\n\npackages:\n\n  host@1.0.0:\n    resolution: {integrity: x}\n    peerDependencies:\n      peer: '*'\n    peerDependenciesMeta:\n      peer:\n        optional: true\n\nsnapshots:\n\n  host@1.0.0:\n    optionalDependencies:\n      peer: 1.0.0\n\n  lib@file:packages/lib: {}\n\n  peer@1.0.0: {}")"
store="$work/store-installed"
put() { # put <store entry> <package> <json>
  local d="$store/$1/node_modules/$2"; mkdir -p "$d"; printf '%s\n' "$3" >"$d/package.json"
}
put host@1.0.0 host '{"name":"host","version":"1.0.0","license":"MIT"}'
put lib@file+packages+lib lib '{"name":"lib","version":"0.0.0"}'
put peer@1.0.0 peer '{"name":"peer","version":"1.0.0","license":"GPL-3.0-only"}'
ln -s ../../peer@1.0.0/node_modules/peer "$store/host@1.0.0/node_modules/peer"
mkdir -p "$store/node_modules"
pnpm_json "$j" "MIT|host@1.0.0"
cov 1 "an installed package the listing leaves out is checked" --modules "$store"
has "...and judged by the table" "$work/out.log" "peer@1.0.0 is licensed GPL-3.0-only"
hasnt "...a workspace package of the repository's own is not" "$work/out.log" "lib@0.0.0"
put peer@1.0.0 peer '{"name":"peer","version":"1.0.0","license":"MIT"}'
cov 0 "...and passes when it is allowed" --modules "$store"
has "...counted" "$work/summary.md" "Checked 2 package versions"
has "...and the log says how many installed ones it compared" "$work/out.log" "2 installed package versions"
has "...and how many came from a manifest" "$work/out.log" "1 read from its manifest"
pnpm_json "$j" "MIT|host@1.0.0" "MIT|peer@1.0.0"
cov 0 "a complete listing reads no manifest" --modules "$store"
has "...and says so" "$work/out.log" "0 read from its manifest"
put tool@https+++example.com+tool.tgz tool '{"name":"tool","version":"3.0.0","license":"MIT"}'
pnpm_json "$j" "MIT|host@1.0.0" "MIT|peer@1.0.0" "MIT|tool@https://example.com/tool.tgz"
cov 0 "an installed tarball dependency is matched by name" --modules "$store"
has "...not read again" "$work/out.log" "0 read from its manifest"
mkdir -p "$store/broken@1.0.0/node_modules/broken"
cov 2 "an installed package with no readable manifest is not a pass" --modules "$store" --report-only
has "...and is named" "$work/out.log" "broken@1.0.0"
cov 2 "a store with nothing in it is not a pass" --modules "$work/no-store"
has "...as incomplete" "$work/out.log" "::error title=License check incomplete::"

echo "== workflow steps against a fixture pnpm project =="
if need pnpm; then
  run_steps() { # run_steps <dir> <exceptions file, relative to dir> [report-only]: detect, install, list, classify
    local dir="$1" exc="$2" report_only="${3:-false}" out="$work/gh-output" rc=0
    : >"$out"; : >"$work/summary.md"
    (
      cd "$dir"
      export GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY="$work/summary.md" RUNNER_TEMP="$work/runner-temp"
      export GITHUB_WORKSPACE="$dir" LICENSE_CHECK="$check"
      mkdir -p "$RUNNER_TEMP"
      bash "$work/step-detect.sh" || { echo "FAILED-STEP: detect"; exit 1; }
      [ "$(sed -n 's/^pnpm=//p' "$out")" = true ] || { echo "FAILED-STEP: detect found no pnpm-lock.yaml"; exit 1; }
      bash "$work/step-pnpm-deps.sh" || { echo "FAILED-STEP: pnpm-deps"; exit 1; }
      bash "$work/step-list.sh" || { echo "FAILED-STEP: list"; exit 1; }
      PNPM_JSON="$(sed -n 's/^file=//p' "$out" | tail -n1)" EXCEPTIONS_FILE="$exc" BASE_EXCEPTIONS="" \
        UNCOVERED="$(sed -n 's/^uncovered=//p' "$out")" WORKDIR=. REPORT_ONLY="$report_only" \
        bash "$work/step-classify.sh"
    ) >"$work/steps.log" 2>&1 || rc=$?
    return "$rc"
  }
  fresh() { local d; d="$(mktemp -d "$work/case.XXXXXX")"; cp -R "$fixtures/$1/." "$d"; echo "$d"; }

  d="$(fresh pnpm-mixed)"
  if run_steps "$d" .github/license-exceptions.json; then bad "fixture: GPL and unknown dependencies fail" "$work/steps.log"
  elif grep -q "FAILED-STEP" "$work/steps.log"; then bad "fixture: failed before the license check" "$work/steps.log"
  else ok "fixture: GPL and unknown dependencies fail"; fi
  has "fixture: names the GPL dependency" "$work/steps.log" "gpl-dep is licensed GPL-3.0-only"
  has "fixture: names the transitive dependency with no license" "$work/steps.log" "nolicense-dep is licensed Unknown"
  hasnt "fixture: a dev-only AGPL dependency is not checked (--prod)" "$work/steps.log" "devonly"
  has "fixture: the dual-licensed dependency is allowed via its BSD option" "$work/summary.md" "| Allowed | 2 | pass |"
  has "fixture: the MPL dependency is listed for review" "$work/summary.md" "| mpl-dep |"

  if run_steps "$d" .github/license-exceptions.json true; then ok "fixture: report-only passes the same project"
  else bad "fixture: report-only passes the same project" "$work/steps.log"; fi
  has "fixture: report-only still names the GPL dependency" "$work/steps.log" "gpl-dep is licensed GPL-3.0-only"
  has "fixture: report-only summary says it would fail" "$work/summary.md" "**would fail** (report-only)"

  mkdir -p "$d/.github"
  cat >"$d/.github/license-exceptions.json" <<'JSON'
{
  "exceptions": [
    {"package": "gpl-dep", "license": "GPL-3.0-only", "approved_by": "test-owner", "date": "2026-12-08", "reason": "fixture"},
    {"package": "nolicense-dep", "license": "Unknown", "approved_by": "test-owner", "date": "2026-12-08", "reason": "fixture"}
  ]
}
JSON
  if run_steps "$d" .github/license-exceptions.json; then ok "fixture: the exceptions file clears both"
  else bad "fixture: the exceptions file clears both" "$work/steps.log"; fi
  has "fixture: ...and they are listed" "$work/summary.md" "| Owner-approved exceptions | 2 | pass |"

  mkdir -p "$d/tools/cli" && printf 'module example.com/cli\n' >"$d/tools/cli/go.mod"
  rm -rf "$d/node_modules"
  (cd "$d" && git init --quiet && git add -A >/dev/null 2>&1 || true)
  run_steps "$d" .github/license-exceptions.json || true
  has "fixture: a lockfile the job cannot read yet is named as not covered" "$work/summary.md" "not yet covered): tools/cli/go.mod"
  has "fixture: single package: the listing is compared with the lockfile" "$work/steps.log" "production packages"

  echo "== workflow steps against a fixture pnpm workspace =="
  check_workspace() { # check_workspace <label> <dir>
    local label="$1" d="$2"
    if run_steps "$d" .github/license-exceptions.json; then bad "$label: a GPL dependency of a package fails" "$work/steps.log"
    elif grep -q "FAILED-STEP" "$work/steps.log"; then bad "$label: failed before the license check" "$work/steps.log"
    else ok "$label: a GPL dependency of a package fails"; fi
    has "$label: names it" "$work/steps.log" "is licensed GPL-3.0-only"
    has "$label: every package's dependencies are checked" "$work/summary.md" "Checked 4 package versions"
    hasnt "$label: a package's dev dependency is not" "$work/steps.log" "devonly"
    has "$label: the listing is complete, without the other platform's optional package" "$work/steps.log" "all 4 production packages"
  }
  check_workspace "workspace" "$(fresh pnpm-workspace)"

  d="$(fresh pnpm-workspace)"
  printf 'nodeLinker: hoisted\n' >>"$d/pnpm-workspace.yaml"
  printf 'node-linker=hoisted\n' >"$d/.npmrc"
  cp -R "$d" "$d.before"
  check_workspace "hoisted linker" "$d"
  has "hoisted linker: the job's own install is isolated" "$d/node_modules/.modules.yaml" "isolated"
  if diff -r -x node_modules "$d.before" "$d" >"$work/diff.log" 2>&1; then ok "hoisted linker: the caller's files are unchanged"
  else bad "hoisted linker: the caller's files are unchanged" "$work/diff.log"; fi

  echo "== an incomplete listing from pnpm =="
  # A pnpm that drops one package from the listing: the job must not pass.
  real_pnpm="$(command -v pnpm)"
  mkdir -p "$work/shim"
  cat >"$work/shim/pnpm" <<SHIM
#!/usr/bin/env bash
if [ "\$1" = licenses ]; then
  "$real_pnpm" "\$@" | python3 -c 'import json,sys; d=json.load(sys.stdin); d.pop("GPL-3.0-only", None); json.dump(d, sys.stdout)'
else
  exec "$real_pnpm" "\$@"
fi
SHIM
  chmod +x "$work/shim/pnpm"
  d="$(fresh pnpm-workspace)"
  rc=0; (PATH="$work/shim:$PATH" run_steps "$d" .github/license-exceptions.json) || rc=$?
  if [ "$rc" -eq 1 ]; then ok "dropped from the listing: still checked and still fails"
  else bad "dropped from the listing: still checked and still fails (exit $rc, want 1)" "$work/steps.log"; fi
  has "dropped from the listing: judged by its manifest" "$work/steps.log" "gpl-dep@1.0.0 is licensed GPL-3.0-only"

  # The same, with the installed copy gone too: nothing to check it from.
  cat >"$work/shim/pnpm" <<SHIM
#!/usr/bin/env bash
if [ "\$1" = licenses ]; then
  "$real_pnpm" "\$@" | python3 -c 'import json,sys; d=json.load(sys.stdin); d.pop("GPL-3.0-only", None); json.dump(d, sys.stdout)'
  rm -rf node_modules/.pnpm/gpl-dep@*
else
  exec "$real_pnpm" "\$@"
fi
SHIM
  d="$(fresh pnpm-workspace)"
  rc=0; (PATH="$work/shim:$PATH" run_steps "$d" .github/license-exceptions.json true) || rc=$?
  if [ "$rc" -eq 2 ]; then ok "incomplete listing: fails, even in report-only"
  else bad "incomplete listing: fails, even in report-only (exit $rc, want 2)" "$work/steps.log"; fi
  has "incomplete listing: names what was not checked" "$work/steps.log" "gpl-dep"
fi

echo "== detect without a pnpm lockfile =="
d="$(mktemp -d "$work/case.XXXXXX")"
(cd "$d" && git init --quiet && printf 'version = 1\n' >uv.lock && git add -A)
: >"$work/gh-output"
(cd "$d" && GITHUB_OUTPUT="$work/gh-output" bash "$work/step-detect.sh") >/dev/null 2>&1
has "a uv-only repo: pnpm=false" "$work/gh-output" "pnpm=false"
has "a uv-only repo: uv.lock is named as not covered" "$work/gh-output" "uncovered=uv.lock"

echo "== workflow wiring =="
wiring() { "$py" - "$workflow" <<'PY'
import re
import sys
import yaml

path = sys.argv[1]
text = open(path).read()
wf = yaml.safe_load(text)
on = wf.get("on", wf.get(True))
errs = []
def need(cond, msg):
    if not cond:
        errs.append(msg)

need(list(on) == ["workflow_call"], "must be reusable only (workflow_call)")
need(wf.get("permissions") == {"contents": "read"}, "workflow permissions must be contents: read only")
job = wf["jobs"]["check"]
need("permissions" not in job, "the job must not widen permissions")
need(job.get("name") == "check", "job name is the check context's second half ('licenses / check')")
need(job["runs-on"] == "${{ fromJSON(vars.USE_SELF_HOSTED_RUNNER != 'false' && github.event.repository.private && '[\"self-hosted\",\"Linux\"]' || '[\"ubuntu-latest\"]') }}",
     "runs-on must be the org's fail-safe runner expression")
uses = [s["uses"] for s in job["steps"] if "uses" in s]
for u in uses:
    need(re.fullmatch(r"actions/(checkout|setup-node)@[0-9a-f]{40}", u.split()[0]) is not None,
         f"only SHA-pinned actions/checkout and actions/setup-node are allowed (got {u})")
need("secrets" not in on["workflow_call"], "the check takes no secrets")
steps = {s.get("id"): s for s in job["steps"] if s.get("id")}
need("--ignore-scripts" in steps["pnpm-deps"]["run"], "install must not run dependency scripts")
need("--frozen-lockfile" in steps["pnpm-deps"]["run"], "install must use the lockfile as is")
need("--prod" in steps["pnpm-deps"]["run"] and "--prod" in steps["list"]["run"], "production dependencies only")
for step in ("pnpm-deps", "list"):
    need("--config.node-linker=isolated" in steps[step]["run"], f"{step} must use the isolated linker")
need("recursive=-r" in steps["list"]["run"] and 'licenses list ${recursive:+"$recursive"}' in steps["list"]["run"],
     "every workspace package must be listed")
need("--modules node_modules/.pnpm" in steps["classify"]["run"], "dropped packages must be read from the install")
need("--lockfile pnpm-lock.yaml" in steps["classify"]["run"], "the listing must be compared with the lockfile")
need('python3 -I "$LICENSE_CHECK"' in steps["classify"]["run"], "classify must run the fetched script isolated (python3 -I)")
need("license-check\\.yml@" in steps["tooling"]["run"], "tooling ref must be read from the license-check.yml pin")
need("continue-on-error" not in steps["classify"], "a failing license must fail the job")
ro = on["workflow_call"]["inputs"].get("report-only", {})
need(ro.get("type") == "boolean" and ro.get("default") is False, "report-only must be a boolean defaulting to false")
need(steps["classify"]["env"].get("REPORT_ONLY") == "${{ inputs.report-only }}", "classify must read report-only")
need('[ "${REPORT_ONLY:-false}" != true ] || args+=(--report-only)' in steps["classify"]["run"],
     "only report-only: true may pass --report-only")
need("${{" not in "".join(s.get("run", "") for s in job["steps"]), "no expressions interpolated into run: (use env)")
for e in errs:
    print(e)
sys.exit(1 if errs else 0)
PY
}
if wiring >"$work/wiring.log" 2>&1; then ok "workflow: permissions, runner, actions, install flags"; else bad "workflow wiring" "$work/wiring.log"; fi

echo
echo "passed: $pass  failed: $fail  skipped: $skip"
[ "$fail" -eq 0 ]
