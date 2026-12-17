#!/usr/bin/env python3
"""license_check.py: sort dependency licenses into the org licensing policy's rows.

Used by:
  .github/workflows/license-check.yml   (the reusable check)
  tests/license-check/run-tests.sh      (self-test)

Input is the JSON that `pnpm licenses list --json --prod` prints: an object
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

`--report-only` reports the same findings (summary and annotations, as
warnings) but exits 0 when a dependency needs sign-off. Bad input still fails.

  license_check.py --pnpm-json FILE [--exceptions FILE] [--base-exceptions FILE]
                   [--summary FILE] [--not-covered TEXT] [--label TEXT]
                   [--report-only]

Exit status: 0 nothing needs sign-off (or --report-only), 1 a dependency needs
owner sign-off, 2 bad input (unreadable pnpm output or a malformed exceptions
file).
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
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
    exceptions = load_exceptions(args.exceptions)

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

    if args.summary:
        with open(args.summary, "a", encoding="utf-8") as fh:
            fh.write(
                render_summary(
                    args.label, deps, allowed, review, failing, excepted, unused, new_exceptions, args
                )
            )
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
    parser.add_argument("--pnpm-json", required=True, help="output of `pnpm licenses list --json --prod`")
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
