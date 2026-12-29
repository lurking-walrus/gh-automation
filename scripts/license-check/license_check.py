#!/usr/bin/env python3
"""license_check.py: sort dependency licenses into the org licensing policy's rows.

Used by:
  .github/workflows/license-check.yml   (the reusable check)
  tests/license-check/run-tests.sh      (self-test)

Input is the JSON that `pnpm licenses list -r --json --prod` prints: an object
keyed by license, each value a list of {name, versions, license, ...}. pnpm 8's
older shape ({name, version, ...}) and its plain-text "No licenses in packages
found" (a project with no dependencies) are read too.

The rows are the "Dependency licenses" table of the org licensing policy
(standards terms pack terms-v0.1.2, docs/legal/licensing-policy.md):

  Allowed           MIT, Apache-2.0, BSD-2-Clause, BSD-3-Clause, ISC, 0BSD,
                    Zlib, Python-2.0, Unlicense, CC0-1.0,
                    BlueOak-1.0.0                                   -> passes
  Review first      MPL-2.0, LGPL-2.1, LGPL-3.0, EPL-2.0,
                    CC-BY-4.0 (content only)                        -> passes,
                    listed in the job summary
  Owner sign-off    GPL-2.0, GPL-3.0, AGPL-3.0, SSPL, BUSL/BSL,
                    Commons Clause, any non-commercial or unknown   -> fails

Only the allowed row is "use freely", so a license the table does not name is
treated as unknown: it fails until the owner signs it off. SPDX expressions
are read as SPDX defines them: `A OR B` takes the better row (the licensee may
choose), `A AND B` the worse, and `A WITH <exception>` keeps A's row for a
known exception (exceptions only add permissions). `-only`, `-or-later` and a
trailing `+` name the same license family as the policy's bare name.

A few packages are allowed by name under their own (non-SPDX) terms, for
every repository (APPROVED_TERMS): the Claude Agent SDK. Only its custom-terms
form passes that way ("SEE LICENSE IN ...", which pnpm reports as "Unknown",
or no license field), so a change to an SPDX license is judged by the table
like any other package. Owner decision, 2026-12-16
(lurking-walrus/infra#24).

An owner-approved exception (--exceptions, a JSON file the repository keeps)
lets a named package with that exact license pass. Only the owner adds one.

With `--lockfile`, the listing is compared with the production packages in
pnpm-lock.yaml (all workspace packages; optional packages of other platforms
are left out, as pnpm leaves them uninstalled, and so is what only an optional
peer brings in). With `--modules`, a package the listing drops is checked from
its installed manifest. One that cannot be checked either way is an error even
with `--report-only`. `--modules` also compares every package the install put
there with the listing, which covers what the lockfile comparison leaves out:
one the listing lacks is checked from its manifest, and one with no readable
manifest, or an empty store, is an error.

`--report-only` reports the same findings (summary and annotations, as
warnings) but exits 0 when a dependency needs sign-off. Bad input still fails.

  license_check.py --pnpm-json FILE [--lockfile FILE [--platform OS/CPU/LIBC]]
                   [--modules DIR]
                   [--exceptions FILE] [--base-exceptions FILE]
                   [--summary FILE] [--not-covered TEXT] [--label TEXT]
                   [--report-only]

Exit status: 0 nothing needs sign-off (or --report-only), 1 a dependency needs
owner sign-off, 2 bad input (unreadable pnpm output or lockfile, an incomplete
listing, or a malformed exceptions file).
"""

from __future__ import annotations

import argparse
import datetime
import glob
import json
import os
import platform
import re
import sys
from collections import Counter
from typing import NamedTuple

POLICY_REF = "licensing policy (terms-v0.1.2), Dependency licenses"

ALLOWED, REVIEW, SIGNOFF = 0, 1, 2

# Keys are lower case, without -only / -or-later / + (see canonical()).
ALLOWED_IDS = {
    "mit",
    "apache-2.0",
    "bsd-2-clause",
    "bsd-3-clause",
    "isc",
    "0bsd",
    "zlib",
    "python-2.0",
    "unlicense",
    "cc0-1.0",
    "blueoak-1.0.0",  # owner decision 2026-12-16, lurking-walrus/infra#24
}
REVIEW_IDS = {
    "mpl-2.0": "Fine as an unmodified library. Name it in the PR description.",
    "lgpl-2.1": "Fine as an unmodified library. Name it in the PR description.",
    "lgpl-3.0": "Fine as an unmodified library. Name it in the PR description.",
    "epl-2.0": "Fine as an unmodified library. Name it in the PR description.",
    "cc-by-4.0": "Content only (data, text, images). Name it in the PR description.",
}
SIGNOFF_IDS = {
    "gpl-2.0": "GPL: can force release of our source",
    "gpl-3.0": "GPL: can force release of our source",
    "agpl-3.0": "AGPL: triggered by offering the software over a network",
    "sspl-1.0": "SSPL: can force release of our source",
    "sspl": "SSPL: can force release of our source",
    "commons-clause": "Commons Clause: forbids selling the software",
}
# SPDX exceptions grant extra permissions, so `X WITH <one of these>` is at
# least as permissive as X. Anything else after WITH is not trusted.
KNOWN_EXCEPTIONS = {
    "llvm-exception",
    "classpath-exception-2.0",
    "gcc-exception-2.0",
    "gcc-exception-3.1",
    "autoconf-exception-2.0",
    "autoconf-exception-3.0",
    "bison-exception-2.2",
    "font-exception-2.0",
    "openjdk-assembly-exception-1.0",
    "swift-exception",
    "linux-syscall-note",
}
# Whole-string spellings that unambiguously mean one SPDX id. Kept short on
# purpose: anything else is read as SPDX or treated as unknown.
ALIASES = {
    "apache 2.0": "Apache-2.0",
    "apache 2": "Apache-2.0",
    "apache2": "Apache-2.0",
    "apache-2": "Apache-2.0",
    "apache license 2.0": "Apache-2.0",
    "apache license, version 2.0": "Apache-2.0",
    "apache license version 2.0": "Apache-2.0",
    "mit license": "MIT",
    "the mit license": "MIT",
    "isc license": "ISC",
}

# Packages the policy allows by name under their own terms, in every
# repository. (package-name pattern, reason). Matches only the package's
# custom-terms form ("SEE LICENSE IN ...", pnpm's "Unknown", or empty);
# any SPDX license on it is classified
# normally. Owner decision, 2026-12-16 (lurking-walrus/infra#24).
APPROVED_TERMS = [
    (
        re.compile(r"@anthropic-ai/claude-agent-sdk(-[a-z0-9]+(-[a-z0-9]+)*)?"),
        "Claude Agent SDK: allowed under its own terms (owner, 2026-12-16)",
    ),
]

UNLISTED = "not on the policy's allowed or review-first lists, so treated as unknown"


class Verdict(NamedTuple):
    row: int
    license: str  # the license (or sub-expression) that decided the row
    reason: str


class Dep(NamedTuple):
    name: str
    version: str | None
    license: str


class InputError(Exception):
    pass


class ParseError(Exception):
    pass


# --- classification ----------------------------------------------------------


def canonical(license_id: str) -> str:
    key = license_id.strip().lower()
    if key.endswith("+"):
        key = key[:-1]
    for suffix in ("-only", "-or-later"):
        if key.endswith(suffix):
            key = key[: -len(suffix)]
    return key


def classify_id(token: str) -> Verdict:
    key = canonical(token)
    if key in ALLOWED_IDS:
        return Verdict(ALLOWED, token, "")
    if key in REVIEW_IDS:
        return Verdict(REVIEW, token, REVIEW_IDS[key])
    if key in SIGNOFF_IDS:
        return Verdict(SIGNOFF, token, SIGNOFF_IDS[key])
    if key.startswith("busl"):
        return Verdict(SIGNOFF, token, "Business Source License: forbids competing commercial use")
    if key in ("", "unknown"):
        return Verdict(SIGNOFF, token, "license unknown (no SPDX license in package.json, or custom terms)")
    if key == "unlicensed":
        return Verdict(SIGNOFF, token, "UNLICENSED: no license granted (this is not the Unlicense)")
    if re.search(r"(^|-)nc(-|$)", key) or "noncommercial" in key or "non-commercial" in key:
        return Verdict(SIGNOFF, token, "non-commercial license")
    return Verdict(SIGNOFF, token, UNLISTED)


def _best(a: Verdict, b: Verdict) -> Verdict:
    return b if b.row < a.row else a


def _worst(a: Verdict, b: Verdict) -> Verdict:
    return b if b.row > a.row else a


class _Parser:
    """SPDX license expression: or := and (OR and)*; and := with (AND with)*;
    with := atom (WITH exception)?; atom := id | ( or )."""

    def __init__(self, text: str):
        self.tokens = re.findall(r"\(|\)|[^\s()]+", text)
        self.i = 0

    def peek(self) -> str | None:
        return self.tokens[self.i] if self.i < len(self.tokens) else None

    def peek_op(self, op: str) -> bool:
        tok = self.peek()
        return tok is not None and tok.upper() == op

    def take(self) -> str | None:
        tok = self.peek()
        self.i += 1
        return tok

    def parse(self) -> Verdict:
        if not self.tokens:
            raise ParseError("empty expression")
        verdict = self.or_expr()
        if self.peek() is not None:
            raise ParseError(f"unexpected {self.peek()!r}")
        return verdict

    def or_expr(self) -> Verdict:
        verdict = self.and_expr()
        while self.peek_op("OR"):
            self.take()
            verdict = _best(verdict, self.and_expr())
        return verdict

    def and_expr(self) -> Verdict:
        verdict = self.with_expr()
        while self.peek_op("AND"):
            self.take()
            verdict = _worst(verdict, self.with_expr())
        return verdict

    def with_expr(self) -> Verdict:
        verdict = self.atom()
        if self.peek_op("WITH"):
            self.take()
            exc = self.take()
            if exc is None or exc in ("(", ")") or exc.upper() in ("AND", "OR", "WITH"):
                raise ParseError("WITH needs an exception id")
            if canonical(exc) not in KNOWN_EXCEPTIONS:
                return Verdict(SIGNOFF, f"{verdict.license} WITH {exc}", "unrecognised license exception")
            return Verdict(verdict.row, f"{verdict.license} WITH {exc}", verdict.reason)
        return verdict

    def atom(self) -> Verdict:
        tok = self.take()
        if tok is None:
            raise ParseError("expression ended early")
        if tok == "(":
            verdict = self.or_expr()
            if self.take() != ")":
                raise ParseError("missing )")
            return verdict
        if tok == ")" or tok.upper() in ("AND", "OR", "WITH"):
            raise ParseError(f"unexpected {tok!r}")
        return classify_id(tok)


def classify(raw: object) -> Verdict:
    """Return the policy row for one package's license string."""
    if not isinstance(raw, str) or not raw.strip():
        return Verdict(SIGNOFF, "", "license unknown (no SPDX license in package.json, or custom terms)")
    text = raw.strip()
    if re.search(r"commons[\s_-]*clause", text, re.I):
        return Verdict(SIGNOFF, text, SIGNOFF_IDS["commons-clause"])
    if re.match(r"see\s+licen[cs]e", text, re.I):
        return Verdict(SIGNOFF, text, "custom license terms (SEE LICENSE IN ...)")
    text = ALIASES.get(re.sub(r"\s+", " ", text).lower(), text)
    try:
        return _Parser(text).parse()
    except ParseError:
        return Verdict(SIGNOFF, text, "could not read the license expression")


def approved_terms(dep: "Dep") -> str | None:
    """The reason a package is allowed by name under its own terms, or None."""
    text = dep.license.strip()
    # pnpm reports a package.json "SEE LICENSE IN ..." license as "Unknown".
    if text and text.lower() != "unknown" and not re.match(r"see\s+licen[cs]e", text, re.I):
        return None
    for pattern, reason in APPROVED_TERMS:
        if pattern.fullmatch(dep.name):
            return reason
    return None


# --- input -------------------------------------------------------------------


def load_pnpm(path: str) -> list[Dep]:
    try:
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
    except OSError as exc:
        raise InputError(f"cannot read {path}: {exc}") from exc
    try:
        data = json.loads(text)
    except json.JSONDecodeError as exc:
        # pnpm prints this as plain text, even with --json, for a project
        # with no dependencies.
        if text.strip().lower() == "no licenses in packages found":
            return []
        raise InputError(f"{path} is not pnpm licenses JSON: {exc}") from exc
    if not isinstance(data, dict):
        raise InputError(f"{path}: expected a JSON object keyed by license")
    deps: set[Dep] = set()
    for key, packages in data.items():
        if not isinstance(packages, list):
            raise InputError(f"{path}: the value for {key!r} is not a list")
        for pkg in packages:
            if not isinstance(pkg, dict) or not isinstance(pkg.get("name"), str):
                raise InputError(f"{path}: an entry under {key!r} has no package name")
            license_ = pkg.get("license", key)
            if not isinstance(license_, str):
                license_ = key if isinstance(key, str) else ""
            versions = pkg.get("versions")
            if versions is None:
                versions = [pkg.get("version")]  # pnpm 8
            if not isinstance(versions, list) or not versions:
                versions = [None]
            for version in versions:
                deps.add(Dep(pkg["name"], version if isinstance(version, str) else None, license_))
    return sorted(deps, key=lambda d: (d.name, d.version or "", d.license))


EXCEPTION_REQUIRED = ("package", "license", "approved_by", "date", "reason")
EXCEPTION_OPTIONAL = ("version",)


def load_exceptions(path: str | None) -> list[dict]:
    """Read and validate the owner-approved exceptions. A missing file is none."""
    if not path or not os.path.exists(path):
        return []
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, json.JSONDecodeError) as exc:
        raise InputError(f"{path}: {exc}") from exc
    if not isinstance(data, dict) or not isinstance(data.get("exceptions"), list):
        raise InputError(f'{path}: expected {{"exceptions": [ ... ]}}')
    extra_top = set(data) - {"exceptions", "_comment", "$comment"}
    if extra_top:
        raise InputError(f"{path}: unknown top-level keys {sorted(extra_top)}")
    errors = []
    for i, entry in enumerate(data["exceptions"]):
        where = f"{path}: exceptions[{i}]"
        if not isinstance(entry, dict):
            errors.append(f"{where} is not an object")
            continue
        unknown = set(entry) - set(EXCEPTION_REQUIRED) - set(EXCEPTION_OPTIONAL)
        if unknown:
            errors.append(f"{where} has unknown keys {sorted(unknown)}")
        for field in EXCEPTION_REQUIRED:
            value = entry.get(field)
            if not isinstance(value, str) or not value.strip():
                errors.append(f"{where} needs a non-empty {field!r}")
        if "version" in entry and (not isinstance(entry["version"], str) or not entry["version"].strip()):
            errors.append(f"{where}: 'version', when given, must be a non-empty string")
        date = entry.get("date")
        if isinstance(date, str) and date.strip():
            try:
                if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", date):
                    raise ValueError
                datetime.date.fromisoformat(date)
            except ValueError:
                errors.append(f"{where}: 'date' must be YYYY-MM-DD (got {date!r})")
    if errors:
        raise InputError("\n".join(errors))
    return data["exceptions"]


def matches(entry: dict, dep: Dep) -> bool:
    if entry["package"] != dep.name or entry["license"].strip() != dep.license.strip():
        return False
    return "version" not in entry or entry["version"] == dep.version


def entry_key(entry: dict) -> str:
    return json.dumps(entry, sort_keys=True)


# --- coverage -----------------------------------------------------------------
#
# The listing is compared with pnpm-lock.yaml, read here rather than through
# pnpm, so that a listing that leaves packages out (pnpm 12 without -r lists
# only a workspace's root package) fails instead of passing. Only the parts of
# lockfile version 9 that name dependencies are read; anything else in the way
# is an error, never a smaller set.

LOCK_SECTIONS = ("importers", "packages", "snapshots")
PLATFORM_KEYS = ("os", "cpu", "libc")
SEMVER = re.compile(r"\d+\.\d+\.\d+([-+][0-9A-Za-z.+-]*)?")


def _unquote(text: str) -> str:
    text = text.strip()
    if len(text) > 1 and text[0] == text[-1] and text[0] in "'\"":
        return text[1:-1].replace("''", "'") if text[0] == "'" else text[1:-1]
    return text


def _pair(line: str) -> tuple[str, str]:
    """Split a `key: value` line; the key may be quoted and may contain colons."""
    body = line.strip()
    match = re.match(r"""('(?:[^']|'')*'|"[^"]*"|.+?):(?:\s+(.*))?$""", body)
    if not match:
        raise InputError(f"pnpm-lock.yaml: cannot read the line {body!r}")
    return _unquote(match[1]), (match[2] or "").strip()


def read_lockfile(path: str) -> tuple[list[dict], dict, dict]:
    """(importers, packages, snapshots) from every document of the lockfile."""
    try:
        with open(path, encoding="utf-8") as fh:
            lines = fh.read().splitlines()
    except OSError as exc:
        raise InputError(f"cannot read {path}: {exc}") from exc
    importers: list[dict] = []  # {"path", "deps": [(name, ref, optional)]}
    packages: dict[str, dict] = {}
    snapshots: dict[str, list] = {}
    versions = 0
    section = entry = group = dep = None
    for line in lines:
        text = line.strip()
        if not text or text.startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        if line == "---":
            section = None
        elif indent == 0:
            key, value = _pair(line)
            section = key if key in LOCK_SECTIONS else None
            if key == "lockfileVersion":
                if _unquote(value).split(".")[0] != "9":
                    raise InputError(f"{path}: lockfileVersion {value} is not supported (9 is)")
                versions += 1
        elif section is None:
            continue
        elif text.startswith("? "):
            raise InputError(f"{path}: cannot read the complex key {text!r}")
        elif indent == 2:
            key, value = _pair(line)
            if value not in ("", "{}"):
                raise InputError(f"{path}: cannot read the entry {text!r}")
            group = dep = None
            if section == "importers":
                entry = {"path": key, "deps": []}
                importers.append(entry)
            elif section == "packages":
                entry = packages.setdefault(key, {})
            else:
                entry = snapshots.setdefault(key, [])
        elif indent == 4:
            key, value = _pair(line)
            group, dep = key, None
            if section == "packages" and key in PLATFORM_KEYS:
                entry[key] = [_unquote(v) for v in value.strip("[]").split(",") if v.strip()]
        elif section == "packages":
            if group in PLATFORM_KEYS and text.startswith("- "):
                entry[group].append(_unquote(text[2:]))
            elif group == "peerDependenciesMeta" and indent == 6:
                dep = _pair(line)[0]
            elif group == "peerDependenciesMeta" and _pair(line) == ("optional", "true"):
                entry.setdefault("optional_peers", set()).add(dep)
        elif group not in ("dependencies", "optionalDependencies"):
            continue
        elif indent == 6:
            key, value = _pair(line)
            if section == "snapshots":
                entry.append((key, _unquote(value), group == "optionalDependencies"))
            else:
                dep = key
        elif indent == 8 and section == "importers":
            key, value = _pair(line)
            if key == "version":
                entry["deps"].append((dep, _unquote(value), group == "optionalDependencies"))
    if not versions or not importers:
        raise InputError(f"{path} is not a pnpm lockfile (no lockfileVersion or importers)")
    return importers, packages, snapshots


def runner_platform() -> str:
    machine = platform.machine().lower()
    cpu = {"x86_64": "x64", "amd64": "x64", "aarch64": "arm64", "armv7l": "arm"}.get(machine, machine)
    osname = "linux" if sys.platform.startswith("linux") else sys.platform
    libc = ""
    if osname == "linux":
        libc = "glibc" if platform.libc_ver()[0] == "glibc" else "musl"
    return f"{osname}/{cpu}/{libc}"


def installable(meta: dict, target: str) -> bool:
    """pnpm's os/cpu/libc rule, for the platform the job installed on."""
    for key, current in zip(PLATFORM_KEYS, target.split("/")):
        wanted = meta.get(key) or []
        if not wanted or not current or wanted == ["any"]:
            continue
        if f"!{current}" in wanted:
            return False
        if current not in wanted and not all(w.startswith("!") for w in wanted):
            return False
    return True


def workspace_copies(path: str) -> set[str]:
    """Names of the repository's own workspace packages that other ones take as
    a copy (file:) rather than a link."""
    importers, _packages, snapshots = read_lockfile(path)
    own = {i["path"] for i in importers}
    copies = set()
    for key in snapshots:
        base = key.split("(", 1)[0]
        at = base.index("@", 1)
        spec = base[at + 1 :]
        if spec.startswith("file:") and spec[5:] in own:
            copies.add(base[:at])
    return copies


def production_packages(path: str, target: str) -> set[tuple[str, str | None]]:
    """(name, version) of every production package the install should have put
    on this platform. A version of None means match by name (local, git and
    tarball dependencies, whose listed version is not in the lockfile key)."""
    importers, packages, snapshots = read_lockfile(path)
    own = {i["path"] for i in importers}
    queue = [d for i in importers for d in i["deps"]]
    seen: set[str] = set()
    wanted: set[tuple[str, str | None]] = set()
    while queue:
        name, ref, optional = queue.pop()
        # link: is a directory of this repository; runtime: is Node.js itself.
        if ref.startswith(("link:", "runtime:")):
            continue
        key = ref if ref in snapshots else f"{name}@{ref}"  # ref is a key for an alias
        if key not in snapshots:
            raise InputError(f"{path}: {name}@{ref} has no entry under snapshots")
        base = key.split("(", 1)[0]
        if optional and not installable(packages.get(base, {}), target):
            continue  # pnpm leaves it, and what only it needs, uninstalled
        if key in seen:
            continue
        seen.add(key)
        # An optional peer does not make something a production package: pnpm
        # records one that only a devDependency provides, and --prod skips it.
        peers = packages.get(base, {}).get("optional_peers", ())
        queue.extend(d for d in snapshots[key] if d[0] not in peers)
        at = base.index("@", 1)
        real, spec = base[:at], base[at + 1 :]
        if spec.startswith("runtime:") or (spec.startswith("file:") and spec[5:] in own):
            continue  # Node.js, or a workspace package of the repository's own
        wanted.add((real, spec.split("+")[0] if SEMVER.fullmatch(spec) else None))
    return wanted


def not_listed(wanted: set, deps: list[Dep]) -> list[tuple[str, str | None]]:
    names = {d.name for d in deps}
    exact = {(d.name, (d.version or "").split("+")[0]) for d in deps}
    return sorted(
        (
            (name, version)
            for name, version in wanted
            if (name not in names if version is None else (name, version) not in exact)
        ),
        key=lambda p: (p[0], p[1] or ""),
    )


def manifest_dep(folder: str, name: str | None = None) -> Dep | None:
    """The package whose package.json is in folder, or None when there is no
    readable manifest (or it is not the package named)."""
    try:
        with open(os.path.join(folder, "package.json"), encoding="utf-8") as fh:
            manifest = json.load(fh)
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(manifest, dict) or not isinstance(manifest.get("name"), str):
        return None
    if name is not None and manifest["name"] != name:
        return None
    version = manifest.get("version")
    license_ = manifest.get("license")
    if isinstance(license_, dict):
        license_ = license_.get("type")
    if not isinstance(license_, str) or not license_.strip():
        license_ = "Unknown"
    return Dep(manifest["name"], version if isinstance(version, str) else None, license_)


def installed(modules: str, name: str, version: str | None) -> list[Dep]:
    """Read a package the listing dropped from its manifest in pnpm's isolated
    store (node_modules/.pnpm). Empty when there is no readable manifest."""
    stem = f"{name.replace('/', '+')}@{version or ''}"
    found: set[Dep] = set()
    for folder in glob.glob(os.path.join(glob.escape(modules), glob.escape(stem) + "*")):
        dep = manifest_dep(os.path.join(folder, "node_modules", name), name)
        if dep is None or (version is not None and str(dep.version).split("+")[0] != version):
            continue
        found.add(dep)
    return sorted(found)


def store_packages(modules: str) -> list[tuple[str, str]]:
    """(store entry, folder) of every package in the isolated store. In an
    entry's node_modules the package itself is a directory and what it depends
    on are links."""
    found = []
    for entry in sorted(glob.glob(os.path.join(glob.escape(modules), "*", "node_modules"))):
        for child in sorted(os.scandir(entry), key=lambda c: c.name):
            if child.name.startswith(".") or not child.is_dir(follow_symlinks=False):
                continue
            inner = sorted(os.scandir(child.path), key=lambda c: c.name) if child.name.startswith("@") else [child]
            found += [
                (os.path.basename(os.path.dirname(entry)), c.path) for c in inner if c.is_dir(follow_symlinks=False)
            ]
    return found


def installed_unlisted(modules: str, deps: list[Dep], own: set[str]) -> tuple[int, list[Dep], list[str]]:
    """Compare what the install put on disk with the listing: how many installed
    package versions there are, those the listing leaves out (read from their
    manifests), and the store entries whose manifest cannot be read. `own` names
    the repository's workspace packages that pnpm copies into the store."""
    names = {d.name for d in deps}
    exact = {(d.name, (d.version or "").split("+")[0]) for d in deps}
    seen: set[tuple[str, str]] = set()
    unlisted: set[Dep] = set()
    unreadable: list[str] = []
    for entry, folder in store_packages(modules):
        ref = entry[entry.find("@", 1) + 1 :]  # the store entry is <name>@<version or source>
        if ref.startswith("runtime+"):
            continue  # Node.js itself
        dep = manifest_dep(folder)
        if dep is None:
            unreadable.append(entry)
            continue
        if ref.startswith("file+") and dep.name in own:
            continue
        version = (dep.version or "").split("+")[0]
        seen.add((dep.name, version))
        # A local, git or tarball install is listed under its source, not the
        # version in its manifest, so it is matched by name.
        by_name = not ref[:1].isdigit()
        if (dep.name in names) if by_name else ((dep.name, version) in exact):
            continue
        unlisted.add(dep)
    return len(seen), sorted(unlisted), unreadable


# --- output ------------------------------------------------------------------


def gh_escape(text: str) -> str:
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def one_line(text: str) -> str:
    """For plain log lines: a control character could start a workflow command."""
    return re.sub(r"[\x00-\x1f\x7f]", " ", text)


def md(text: object) -> str:
    out = str(text).replace("\r", " ").replace("\n", " ").replace("|", "\\|")
    return out.replace("<", "&lt;").replace(">", "&gt;") or " "


def label(dep: Dep) -> str:
    return f"{dep.name}@{dep.version}" if dep.version else dep.name


def run(args: argparse.Namespace) -> int:
    deps = load_pnpm(args.pnpm_json)
    listed = len(deps)
    exceptions = load_exceptions(args.exceptions)
    wanted = missing = None
    if args.lockfile:
        wanted = production_packages(args.lockfile, args.platform or runner_platform())
        missing = []
        for name, version in not_listed(wanted, deps):
            found = installed(args.modules, name, version) if args.modules else []
            if not found:
                missing.append(f"{name}@{version}" if version else name)
                continue
            deps = deps + found
            for dep in found:
                print(one_line(f"manifest {label(dep)}  {dep.license}  (not in pnpm's listing; read from the install)"))

    compared = None
    unreadable: list[str] = []
    if args.modules:
        own = workspace_copies(args.lockfile) if args.lockfile else set()
        compared, unlisted, unreadable = installed_unlisted(args.modules, deps, own)
        for dep in unlisted:
            print(one_line(f"manifest {label(dep)}  {dep.license}  (not in pnpm's listing; read from the install)"))
        deps = deps + unlisted

    new_exceptions: list[dict] = []
    if args.base_exceptions is not None:
        try:
            base = load_exceptions(args.base_exceptions)
        except InputError:
            base = []
        base_keys = {entry_key(e) for e in base}
        new_exceptions = [e for e in exceptions if entry_key(e) not in base_keys]

    allowed: list[tuple[Dep, Verdict]] = []
    review: list[tuple[Dep, Verdict]] = []
    failing: list[tuple[Dep, Verdict]] = []
    excepted: list[tuple[Dep, Verdict, dict]] = []
    used: set[int] = set()
    for dep in deps:
        verdict = classify(dep.license)
        if verdict.row == ALLOWED:
            allowed.append((dep, verdict))
            continue
        terms = approved_terms(dep)
        if terms is not None:
            allowed.append((dep, Verdict(ALLOWED, dep.license, terms)))
            print(one_line(f"allowed  {label(dep)}  {dep.license}  ({terms})"))
            continue
        hit = next((i for i, e in enumerate(exceptions) if matches(e, dep)), None)
        if hit is not None:
            used.add(hit)
            excepted.append((dep, verdict, exceptions[hit]))
        elif verdict.row == REVIEW:
            review.append((dep, verdict))
        else:
            failing.append((dep, verdict))
    unused = [e for i, e in enumerate(exceptions) if i not in used]

    # Log and annotations.
    finding = (
        "::warning title=Dependency license needs owner sign-off (report-only)::"
        if args.report_only
        else "::error title=Dependency license needs owner sign-off::"
    )
    for dep, verdict in failing:
        print(finding + gh_escape(f"{label(dep)} is licensed {dep.license or '(none)'}: {verdict.reason}"))
    for dep, verdict in review:
        print(one_line(f"review   {label(dep)}  {dep.license}  ({verdict.reason})"))
    for dep, _verdict, entry in excepted:
        approved = f"approved by {entry['approved_by']} on {entry['date']}"
        print(one_line(f"excepted {label(dep)}  {dep.license}  ({approved})"))
    for entry in unused:
        print(
            "::warning title=Unused license exception::"
            + gh_escape(f"{entry['package']} ({entry['license']}) matches no dependency; remove it")
        )
    for entry in new_exceptions:
        print(
            "::warning title=License exception added in this PR::"
            + gh_escape(
                f"{entry['package']} ({entry['license']}), approved_by {entry['approved_by']}. "
                "Exceptions are the owner's sign-off: confirm it is his before merging."
            )
        )
    if args.not_covered:
        print("::notice title=License check coverage::" + gh_escape(f"Not checked: {args.not_covered}"))
    print(
        f"{len(deps)} package versions: {len(allowed)} allowed, {len(review)} review first, "
        f"{len(excepted)} owner-approved exceptions, {len(failing)} need owner sign-off"
    )
    if failing and args.report_only:
        print("Report-only: not failing the check for these.")
    incomplete = ""
    if missing:
        shown = ", ".join(missing[:20]) + (f" and {len(missing) - 20} more" if len(missing) > 20 else "")
        incomplete = (
            f"{len(missing)} of {len(wanted)} production packages in the lockfile are missing from "
            f"the license listing, so they were not checked: {shown}"
        )
    elif unreadable:
        shown = ", ".join(unreadable[:20]) + (f" and {len(unreadable) - 20} more" if len(unreadable) > 20 else "")
        incomplete = f"{len(unreadable)} installed packages have no readable package.json, so they were not checked: {shown}"
    elif compared == 0 and wanted:
        incomplete = (
            f"the lockfile has production packages but none is installed under {args.modules}, "
            "so the listing could not be compared with the install"
        )
    if incomplete:
        print("::error title=License check incomplete::" + gh_escape(incomplete))
    elif wanted is not None:
        print(f"Coverage: all {len(wanted)} production packages the lockfile requires were checked.")
    if compared is not None and not incomplete:
        print(
            f"Coverage: all {compared} installed package versions were checked "
            f"(read from manifests because the listing lacks them: {len(deps) - listed})."
        )

    if args.summary:
        with open(args.summary, "a", encoding="utf-8") as fh:
            fh.write(
                render_summary(
                    args.label, deps, allowed, review, failing, excepted, unused, new_exceptions, args
                )
            )
            if incomplete:
                fh.write(f"\n### Incomplete: the check fails\n\n{md(incomplete)}\n")
    # An incomplete listing is bad input: report-only does not pass it.
    if incomplete:
        return 2
    return 1 if failing and not args.report_only else 0


def render_summary(title, deps, allowed, review, failing, excepted, unused, new_exceptions, args) -> str:
    lines = [f"## Dependency licenses{f' ({md(title)})' if title else ''}", ""]
    lines.append(
        f"Checked {len(deps)} package versions (production dependencies, from `pnpm licenses list`) "
        f"against the {POLICY_REF}."
    )
    lines += ["", "| Row | Package versions | Result |", "| --- | ---: | --- |"]
    lines.append(f"| Allowed | {len(allowed)} | pass |")
    lines.append(f"| Review first | {len(review)} | pass; name each in the PR description |")
    lines.append(f"| Owner-approved exceptions | {len(excepted)} | pass |")
    if not failing:
        result = "pass"
    elif args.report_only:
        result = "**would fail** (report-only)"
    else:
        result = "**fails**"
    lines.append(f"| Owner sign-off required | {len(failing)} | {result} |")
    if failing and args.report_only:
        lines += [
            "",
            "Report-only: this check is not failing for these packages. They still need the owner's "
            "sign-off; the check fails on them once report-only is turned off.",
        ]

    if failing:
        heading = "report-only, not failing this run" if args.report_only else "fails the check"
        lines += [
            "",
            f"### Owner sign-off required ({heading})",
            "",
            "| Package | Version | License | Why |",
            "| --- | --- | --- | --- |",
        ]
        for dep, verdict in failing:
            lines.append(
                f"| {md(dep.name)} | {md(dep.version or '-')} | {md(dep.license or '(none)')} "
                f"| {md(verdict.reason)} |"
            )
        exc_file = args.exceptions_display or "the repository's exceptions file"
        lines += [
            "",
            "To clear one: drop or replace the dependency, or the owner signs it off by adding an entry to "
            f"`{md(exc_file)}` in a PR (`package`, `license` exactly as listed here, optional `version`, "
            "`approved_by`, `date` as YYYY-MM-DD, `reason`). Only the owner adds an exception.",
        ]

    if review:
        lines += [
            "",
            "### Review first (passes; name these in the PR description)",
            "",
            "| Package | Version | License | Note |",
            "| --- | --- | --- | --- |",
        ]
        for dep, verdict in review:
            lines.append(
                f"| {md(dep.name)} | {md(dep.version or '-')} | {md(dep.license)} | {md(verdict.reason)} |"
            )

    if excepted:
        lines += [
            "",
            "### Owner-approved exceptions",
            "",
            "| Package | Version | License | Approved by | Date | Reason |",
            "| --- | --- | --- | --- | --- | --- |",
        ]
        for dep, _verdict, entry in excepted:
            lines.append(
                f"| {md(dep.name)} | {md(dep.version or '-')} | {md(dep.license)} "
                f"| {md(entry['approved_by'])} | {md(entry['date'])} | {md(entry['reason'])} |"
            )

    if new_exceptions:
        lines += ["", "### Exceptions added or changed in this PR", ""]
        lines.append("Each is the owner's sign-off. Confirm it is his before this merges.")
        lines.append("")
        for entry in new_exceptions:
            lines.append(
                f"- {md(entry['package'])} ({md(entry['license'])}), approved_by {md(entry['approved_by'])}"
            )

    if unused:
        lines += ["", "### Unused exceptions", ""]
        for entry in unused:
            lines.append(
                f"- {md(entry['package'])} ({md(entry['license'])}) matches no dependency; remove it."
            )

    if allowed:
        counts = Counter(v.license for _d, v in allowed)
        lines += ["", f"<details><summary>Allowed licenses ({len(allowed)} package versions)</summary>", ""]
        lines += ["| License | Package versions |", "| --- | ---: |"]
        for lic, n in sorted(counts.items(), key=lambda kv: (-kv[1], kv[0])):
            lines.append(f"| {md(lic)} | {n} |")
        lines += ["", "</details>"]

    if args.not_covered:
        lines += ["", f"Not checked by this job (not yet covered): {md(args.not_covered)}."]
    lines.append("")
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--pnpm-json", required=True, help="output of `pnpm licenses list -r --json --prod`")
    parser.add_argument(
        "--lockfile",
        help="pnpm-lock.yaml; fail if the listing leaves out any of its production packages",
    )
    parser.add_argument(
        "--modules",
        help="node_modules/.pnpm of an isolated install: check installed packages the listing drops from their manifests",
    )
    parser.add_argument("--platform", help="os/cpu/libc the install ran on (default: this machine's)")
    parser.add_argument("--exceptions", help="owner-approved exceptions JSON (missing file = none)")
    parser.add_argument("--exceptions-display", help="how to name the exceptions file in the summary")
    parser.add_argument(
        "--base-exceptions",
        help="the base branch's exceptions file; entries not in it are flagged as added in this PR",
    )
    parser.add_argument("--summary", help="append a Markdown report here (the job summary)")
    parser.add_argument("--not-covered", default="", help="lockfiles present but not checked")
    parser.add_argument("--label", default="", help="shown in the summary heading, e.g. the directory")
    parser.add_argument(
        "--report-only",
        action="store_true",
        help="report findings but exit 0 when a dependency needs sign-off (bad input still fails)",
    )
    args = parser.parse_args(argv)
    try:
        return run(args)
    except InputError as exc:
        for line in str(exc).splitlines():
            print("::error title=License check input::" + gh_escape(line))
        return 2


if __name__ == "__main__":
    sys.exit(main())
