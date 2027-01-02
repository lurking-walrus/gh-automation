# gh-automation

Central, reusable GitHub Actions workflows shared across my repositories, so the
logic lives in one place instead of being copy-pasted into every repo.

> Historical/superseded docs and records for this repo live under
> [`archive/`](archive/). That folder reflects past decisions or state — it is
> not current, and should not be used to understand this repo or to inform new
> work.

## Scope

This repo works around a specific gap: GitHub **personal accounts** have no
org-level required workflows, org rulesets, or org-wide Actions/Dependabot
policy — every repo's settings are independent, so getting consistent, safe
dependency automation across many personal repos means stamping the same
config onto each one individually. That's what `scripts/rollout.sh` does, and
it's the reason this repo exists at all.

**If your repos live in a GitHub organization, don't use this pattern.**
Organizations can enforce reusable workflows and required status checks
centrally through organization-level rulesets and an org-wide Actions policy,
instead of stamping caller files and a ruleset onto every repo individually.
Reach for those first — this repo's per-repo approach is a personal-account
workaround, not a recommendation for org use.

## Versioning

Releases are tagged `vX.Y.Z` (immutable) with a floating major tag `vX` that's
moved to the latest `vX.y.z` on each release — the same convention most GitHub
Actions use. **Callers should pin to `@v1`**, not `@main`: `@main` changes the
instant a commit lands here, with no review step on the consumer's side, while
`@v1` only moves when a release is deliberately cut. `scripts/release.sh` cuts
releases; see its `--help` for usage. The **Release** workflow
(`.github/workflows/release.yml`) runs that same script on `main` from the
Actions tab, so a release needs no local checkout:

```bash
gh workflow run release.yml -R lurking-walrus/gh-automation -f version=v1.3.0
```

## Workflows

Private callers run on the self-hosted Linux fleet unless their
`USE_SELF_HOSTED_RUNNER` variable is exactly `false`, which selects
GitHub-hosted runners. The default is the fleet on purpose: on GitHub Free a
private repository can't read organization variables, and hosted minutes are
billing-blocked, so an opt-in default left every private job with no runner. A
public repo always runs on `ubuntu-latest`, because a fork PR on a public repo
would otherwise get arbitrary code execution on the runner.

### `ci.yml`
Standardized CI for template-derived Node/TypeScript repos: Biome lint/format,
type-check, unit tests (Vitest), build, an optional DB migration guard, and a
Semgrep security scan (blocks on ERROR-severity findings only) — one job per
check. Call it:

```yaml
# .github/workflows/ci.yml in a consuming repo
name: CI
on:
  pull_request:
  push:
    branches: [main]
concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true
jobs:
  ci:
    uses: lurking-walrus/gh-automation/.github/workflows/ci.yml@v1
    with:
      node-version: "24"          # optional
      migration-check: true       # optional, for repos with src/db/schema.ts
      security-scan: true         # optional, defaults to true
```

Required-check contexts: **`ci / Lint & format (Biome)`**, **`ci / Type check`**,
**`ci / Unit tests (Vitest)`**, **`ci / Build`** — plus **`ci / DB migration
check`** when `migration-check: true`.

`apply-migrations: true` (with `migration-check`) also applies every drizzle
migration to a throwaway Postgres, from empty and on top of the base branch's,
and fails if the result differs from `src/db/schema.ts`. `seed-file` names an SQL
file of made-up rows to load before the pull request's migrations. The job then
needs a runner that can start a service container: a private repository on
self-hosted runners names one with `service-runner-labels` (a JSON list).
Public repositories always use GitHub-hosted runners.

### `e2e-nightly.yml`
One app's Playwright suite against a production build, by default on a
throwaway Postgres. The caller owns the schedule. Run it nightly, not as a
merge gate.

```yaml
# .github/workflows/e2e-nightly.yml in a consuming repo
name: E2E (nightly)
on:
  schedule:
    - cron: "47 8 * * *" # a minute no other nightly uses
  workflow_dispatch:
permissions:
  contents: read
jobs:
  e2e:
    uses: lurking-walrus/gh-automation/.github/workflows/e2e-nightly.yml@<sha>
    # with:
    #   database: false         # an app with no database
```

Check context: **`e2e / End-to-end tests`**. The repository needs a `.nvmrc`
and a `pnpm-lock.yaml`, and the app provides:

- a `playwright.config.ts` that starts the built app, not the dev server, when
  `E2E_SERVER` is `start`;
- a suite that works against a production build: no dev-only routes, console
  mail links or `NODE_ENV` shortcuts;
- stand-ins for hosted services, and a database client that reaches a
  Postgres without TLS (`?sslmode=disable` through `env` if it forces TLS).

The job sets `E2E_SERVER=start`, `NEXT_PUBLIC_APP_URL=http://localhost:3000`,
a generated `BETTER_AUTH_SECRET` and, with a database, `DATABASE_URL`.

| Input | Default |
| --- | --- |
| `database` | `true`. `false` starts no Postgres, sets no `DATABASE_URL` and skips migrations |
| `playwright-image` | Digest-pinned image matching `@playwright/test` (checked before the build) |
| `migrate-command` | `pnpm exec drizzle-kit migrate` |
| `build-command` | `pnpm exec next build` |
| `test-command` | `pnpm exec playwright test --workers=1` |
| `env` | Empty. Non-secret `KEY=VALUE` lines, overriding the job's own |
| `service-runner-labels` | Empty. Private repositories only, as in `ci.yml` |

There is no secrets input. In a public repository the log and the report
(uploaded for failed runs, kept 7 days) are public.

### `auto-merge.yml`
Turns on GitHub auto-merge (squash by default) for every non-draft,
same-repository PR that Dependabot did not open, so a green PR lands without
anyone clicking Merge. GitHub still holds each PR until the default branch's
required checks pass, so the repo **must have required checks** — with none,
GitHub refuses to enable auto-merge rather than merging instantly. Fork PRs are
never auto-merged. Dependabot PRs are left to `dependabot-auto-merge.yml`.

```yaml
# .github/workflows/auto-merge.yml in a consuming repo
name: Auto-merge
on:
  pull_request:
    types: [opened, reopened, ready_for_review]
permissions:
  contents: write
  pull-requests: write
jobs:
  auto-merge:
    uses: lurking-walrus/gh-automation/.github/workflows/auto-merge.yml@<sha>
    with:
      require-token: true   # set where push workflows deploy or publish
    secrets:
      AUTOMATION_APP_PRIVATE_KEY: ${{ secrets.AUTOMATION_APP_PRIVATE_KEY }}
```

The repo also needs **Allow auto-merge** and **Always suggest updating pull
request branches** turned on (`gh api -X PATCH repos/OWNER/REPO -F
allow_auto_merge=true -F allow_update_branch=true`).

`AUTOMATION_APP_PRIVATE_KEY` here is the org **Actions** secret (the Dependabot
workflow reads the org Dependabot secret of the same name); see
[the automation App](#lurking-walrus-the-automation-app). Without it the merge
is made with `GITHUB_TOKEN` and triggers no push workflows on main; with
`require-token: true` the job fails instead and the PR waits for a hand merge.

### `dependabot-auto-merge.yml`
Auto-merges Dependabot PRs — patch, minor **and major** — once the calling
repo's required status checks pass: green CI is the whole gate. A caller can
hold majors for manual review with `merge-majors: false`. By default it does
not hand the merge to GitHub's auto-merge: once the required checks are green
it merges itself under a per-repo lock after re-checking the lockfile against
the current base — see [The lockfile merge race](#the-lockfile-merge-race).

**No runner waits for CI** (`wait-mode: event`, the default). The PR's check
reads the required checks once and exits if they are still running. The
caller's `workflow_run` trigger brings it back: when a listed CI workflow
completes on a Dependabot branch, a seconds-long job re-runs the PR's
`pull_request` run of this workflow, which reads the checks again. List every
workflow that reports a required check under `workflow_run.workflows` (their
`name:`s). A required check from outside Actions raises no `workflow_run`; if
it finishes last, the PR waits for the next push or a manual re-run.
`wait-mode: poll` restores the old wait, which holds a runner for up to
`wait-timeout-minutes`.
Call it:

```yaml
# .github/workflows/dependabot-auto-merge.yml in a consuming repo
name: Dependabot auto-merge
on:
  pull_request:
  workflow_run:
    workflows: [CI, Lockfile]   # every workflow that reports a required check
    types: [completed]
permissions:
  contents: write
  pull-requests: write
  actions: write                # the workflow_run path re-runs the pull_request run
jobs:
  automerge:
    uses: lurking-walrus/gh-automation/.github/workflows/dependabot-auto-merge.yml@v1
    with:
      require-token: true        # fail rather than merge with GITHUB_TOKEN
      # merge-majors: false      # optional; hold majors for manual review
      # recheck-before-merge: true   # default; false = legacy `gh pr merge --auto`
      # working-directory: "."       # where the lockfile lives (pre-merge re-check)
      # ecosystems: auto             # as in lockfile-guard.yml
      # wait-mode: event             # default; poll = hold a runner while CI runs
      # wait-timeout-minutes: 60     # wait-mode: poll only
    secrets:
      AUTOMATION_APP_PRIVATE_KEY: ${{ secrets.AUTOMATION_APP_PRIVATE_KEY }}
```

**Which token merges decides whether anything runs after the merge.** Events
caused by `GITHUB_TOKEN` never start workflow runs, so a merge made with
`GITHUB_TOKEN` lands on `main` without triggering that repo's `push`
workflows: no CI run on `main`, no Pages deploy, no image publish, no release.
Both auto-merge workflows therefore merge with the automation App's token
(below), which attributes the merge to the App's bot and starts push workflows
normally.

Without the App the workflow falls back to `GITHUB_TOKEN` and logs a warning
(`Running with GITHUB_TOKEN (no automation App)`, and again at merge time) —
nothing runs on `main` afterwards, including the lockfile backstop.
`require-token: true` turns that fallback into a failure, which is the right
setting for any repo whose `push` workflows matter; `scripts/rollout.sh`
writes new callers that way.

#### Lurking-Walrus: the automation App

Both auto-merge workflows use an installation token from the org's
`lurking-walrus-org-automation` GitHub App. A caller passes its key by name:

```yaml
    secrets:
      AUTOMATION_APP_PRIVATE_KEY: ${{ secrets.AUTOMATION_APP_PRIVATE_KEY }}
```

When that secret and the org variable `AUTOMATION_APP_CLIENT_ID` are both set
(or the `app-client-id` input, for an org whose variable has another name),
the job mints a one-hour token for the caller's repository only (Contents,
Pull requests, Workflows: write; plus Checks and Commit statuses: read for the
Dependabot wait) and merges with it. The key is both an org Actions secret and
an org Dependabot secret under the same name, so neither workflow needs a
per-repo secret. Another org installs its own App with those permissions and
sets the same two names (or passes `app-client-id`).

The `AUTOMERGE_TOKEN` personal access token these workflows used to fall back
to has been removed: the App token is the only credential. The secret input is
no longer declared, so a caller that still passes `AUTOMERGE_TOKEN:` fails
validation; delete that line from the caller.

Do **not** pass `secrets: inherit`; pass `AUTOMATION_APP_PRIVATE_KEY` by name. Inheriting
would hand the called workflow every secret in the calling repo for no benefit
— and the Semgrep step in `ci.yml` flags it as an ERROR-severity finding, which
blocks the caller's build.

### `deploy-guards.yml`
Stops a pull request that would let an unattended deploy print a secret into
the Actions log, and optionally one whose new migration destroys data.

```yaml
# .github/workflows/deploy-guards.yml in a consuming repo
name: Deploy guards
on:
  pull_request:
    types: [opened, synchronize, reopened, labeled, unlabeled]
concurrency:
  group: ${{ github.workflow }}-${{ github.event.pull_request.number }}
  cancel-in-progress: true
permissions:
  contents: read
jobs:
  deploy-guards:
    uses: lurking-walrus/gh-automation/.github/workflows/deploy-guards.yml@<sha>
```

| Input | What it does |
| --- | --- |
| `extra-deploy-pattern` | Extended regular expression for the repository's own deploy commands. It adds to the built-in SST and `db:deploy` pattern and cannot replace it. |
| `migrations-path` | git pathspec of migration files. Set it to fail new destructive SQL, and SQL the check cannot read, unless the PR has the `destructive-migration` label. |

A mutating `aws lambda` call must send its answer to `/dev/null` or narrow it with
a literal `--query` that leaves out the environment (written on the call, or in a
variable assigned in the same file).

Required-check contexts: **`deploy-guards / Deploy logs print no secrets`**,
plus **`deploy-guards / Destructive migration check`** with `migrations-path`.

Deploy jobs run their commands through the same guard, from the same commit:

```yaml
      - uses: lurking-walrus/gh-automation/actions/guard-deploy-log@<sha>
      - run: '"$GUARD_DEPLOY_LOG" pnpm sst deploy --stage production'
```

The scripts live in `scripts/deploy-guards/` and are never copied into a
caller. The workflow fetches them at `job.workflow_sha`, its own commit, with
no token: this repository is public, so private callers need no extra
permission or secret.

**Self-test.** `tests/deploy-guards/run-tests.sh` runs each guard against input
it must pass and input it must refuse; `deploy-guards-selftest.yml` also proves
the action fails a command that prints a fake secret.

### `secret-scan.yml`
gitleaks over the history of `HEAD`, pinned and checksum-verified, on x64 and
ARM64 runners. Private repositories also get the redacted report as an artifact.

```yaml
jobs:
  secret-scan:
    uses: lurking-walrus/gh-automation/.github/workflows/secret-scan.yml@<sha>
```

Run it on `pull_request` and on pushes to the default branch. Required-check
context: **`secret-scan / Gitleaks (full history)`**. Inputs: `config-path`,
`full-history`, `harden-runner` (audit mode, off by default),
`timeout-minutes`, and `gitleaks-version` with its two checksums.

### Guard actions: the same checks under your own check name
A reusable workflow reports as `<caller job> / <job>`. A repository whose rules
require a check by its plain name keeps its own job and uses these as steps, so
nothing in the rules changes. Each checks the repository out itself and needs
only `contents: read`.

```yaml
jobs:
  deploy-log-secrets:
    name: Deploy logs print no secrets
    runs-on: ubuntu-latest
    steps:
      - uses: lurking-walrus/gh-automation/actions/deploy-guards@<sha>
        with:
          extra-deploy-pattern: 'tofu[[:space:]]+apply'

  gitleaks:
    name: Gitleaks (full history)
    runs-on: ubuntu-latest
    steps:
      - uses: lurking-walrus/gh-automation/actions/secret-scan@<sha>
```

| Action | Inputs |
| --- | --- |
| `actions/deploy-guards` | `extra-deploy-pattern` |
| `actions/check-migrations` | `migrations-path` (required; call it on `pull_request` only, with the `labeled` and `unlabeled` types) |
| `actions/secret-scan` | `all-branches` (default `true`, unlike `secret-scan.yml`), `config-path` |

Moving a repository over: pass its current deploy pattern, unchanged, as
`extra-deploy-pattern`, so nothing it flags today stops being flagged.

### Deploy check actions
Two steps of an SST deploy job. Both need no token or permission and no
checkout of their own.

```yaml
      # First in the job: fail before anything changes.
      - uses: lurking-walrus/gh-automation/actions/require-deploy-values@<sha>
        env:
          AWS_DEPLOY_ROLE_ARN: ${{ vars.AWS_DEPLOY_ROLE_ARN }}
        with:
          names: AWS_DEPLOY_ROLE_ARN

      # After the deploy.
      - uses: lurking-walrus/gh-automation/actions/check-deployed-site@<sha>
        id: site
```

| Action | Inputs | Outputs |
| --- | --- | --- |
| `actions/require-deploy-values` | `names` (required): environment variable names, separated by spaces or new lines. Put their values in the step's `env`. An empty one fails the step; only names are printed. | none |
| `actions/check-deployed-site` | `url` (optional) | `url` |

`check-deployed-site` needs `/` and one `/_next/static` asset to answer 2xx,
and tries 6 times, 20 seconds apart. Without `url` it reads `.sst/outputs.json`,
then the deploy output saved in `$RUNNER_TEMP/sst-deploy.txt`, so the deploy
step must leave one of them. "Health check not run" means a proxy refused every
request, so the site was never asked; the step still fails.

The scripts live in `scripts/deploy-checks/`; `tests/deploy-checks/run-tests.sh`
tests them and `deploy-checks-selftest.yml` uses both actions.

### `render-smoke.yml`
Builds the app for production and runs its own `pnpm smoke` script. The list of
routes to check stays in the app.

```yaml
jobs:
  render-smoke:
    uses: lurking-walrus/gh-automation/.github/workflows/render-smoke.yml@<sha>
```

Required-check context: **`render-smoke / Render smoke (prod build)`**. Inputs:
`env` (placeholder `NAME=value` lines, never secrets), `build-command`,
`smoke-command`, `working-directory`, `timeout-minutes`.

### `neon-preview.yml`
A Neon database branch per pull request, migrated, with a schema-diff comment,
deleted when the PR closes. Does nothing until the caller sets the
`NEON_PROJECT_ID` variable.

```yaml
on:
  pull_request:
    types: [opened, reopened, synchronize, closed]
jobs:
  neon-preview:
    permissions:
      contents: read
      pull-requests: write
    uses: lurking-walrus/gh-automation/.github/workflows/neon-preview.yml@<sha>
    secrets:
      NEON_API_KEY: ${{ secrets.NEON_API_KEY }}
```

| Input | Default | What it does |
| --- | --- | --- |
| `orm` | `drizzle` | `drizzle` or `prisma`. |
| `db-url-output` | `db_url_pooled` | `create-branch-action` output used as `DATABASE_URL`. An empty one fails the job. |
| `self-hosted-labels` | `["self-hosted","Linux","X64"]` | Labels for private callers on the fleet; `["ubuntu-latest"]` keeps the key off it. |
| `require-self-hosted-guard` | `false` | Create the branch only when `USE_SELF_HOSTED_RUNNER` is `false`. |
| `prisma-working-directory`, `verify-migration-status` | `.`, `false` | Prisma only. |
| `node-version`, `pnpm-version` | empty | Empty reads `.nvmrc` and `packageManager`. |
| `expires-after-days` | `14` | Neon removes the branch by itself after this. 1 to 30. |
| `schema-diff-allow-unsecure-node` | `false` | Workaround for the diff action's Node version. |

A preview branch is removed by the cleanup job when its PR closes, and failing
that by the expiry: a cancelled cleanup run, or a PR closed by a workflow's
`GITHUB_TOKEN` (which starts no run), leaves it until then. Both jobs name only
`preview/pr-<number>` and refuse a branch Neon marks default, primary or
protected. They share one concurrency group per PR, so they never overlap.

### `lockfile-guard.yml`
Proves a repo's lockfile is well-formed and in sync with its manifest.
Ecosystem-detecting: one workflow serves pnpm, npm and uv repos, and a repo
with none of those lockfiles passes. Every check runs on whichever lockfiles
exist:

| Check | Applies to | Fails on |
| --- | --- | --- |
| Strict parse | `pnpm-lock.yaml`, `package-lock.json`, `uv.lock` | syntax errors, **duplicate mapping keys**, empty file, git conflict markers |
| `pnpm install --frozen-lockfile --lockfile-only` | pnpm | `package.json` / lockfile drift, anything pnpm itself calls `ERR_PNPM_BROKEN_LOCKFILE` |
| `npm ci --dry-run` | npm | `package.json` / `package-lock.json` drift |
| `uv lock --check` | uv | `pyproject.toml` / `uv.lock` drift |

It is **not skippable for any actor**: there is no `if:` on the actor, so
`dependabot[bot]` PRs are checked like every other (they are the main source
of lockfile corruption). On a `pull_request` it also merges the *current* base
branch tip into the checkout first (`merge-base: true`), because GitHub's
pre-computed merge ref can be stale — see below. Add no new third-party
actions: it uses the same pinned `checkout`, `setup-node` and `setup-uv` as the
other workflows here, plus plain shell and Python.

Call it. Include `push` to the default branch, and `merge_group` if the repo
uses a merge queue, so the same check runs on the code that actually lands:

```yaml
# .github/workflows/lockfile.yml in a consuming repo
name: Lockfile
on:
  pull_request:
  push:
    branches: [main]
  merge_group:        # only if the repo uses a merge queue
jobs:
  lockfile:
    uses: lurking-walrus/gh-automation/.github/workflows/lockfile-guard.yml@v1
    # with:             # all optional; existing callers need none of this
    #   working-directory: "."   # where the lockfile lives
    #   ecosystems: auto         # or "pnpm,uv"; a named ecosystem without its lockfile fails
    #   node-version: "24"
    #   pnpm-version: ""         # default: package.json packageManager pin, else 10
    #   merge-base: true
    #   strict-only: false       # true = strict parse only (the push backstop)
    #   tooling-ref: ""          # default: the ref you pinned this workflow to
    #   tooling-repository: ""   # default: the owner/repo you pinned this workflow to
```

Required-check context: **`lockfile / integrity`**.

**What the guard cannot do on its own.** A PR check is a snapshot of one base
commit; it cannot see a PR that merges after it ran. That is the lockfile
merge race — see [below](#the-lockfile-merge-race) for the two controls that
close it.

**Where the checks live.** The detect and strict-parse logic is one script,
[`scripts/lockfile-check/lockfile-check.sh`](scripts/lockfile-check/lockfile-check.sh)
(+ `lockfile_strict.py`), used by both this workflow and the auto-merge
pre-merge re-check. A reusable workflow cannot read its own repo's files, so
each workflow fetches that script with plain `git` from the repository and at
the ref the caller pinned it to (both read from the caller's workflow file,
found through `github.workflow_ref`; full 40-char SHAs, tags and branches all
work), or from `tooling-repository` / at `tooling-ref` if set. No owner is
written into the workflows, so a fork under another owner runs unedited;
`tests/tooling-source/run-tests.sh` proves it for every workflow that fetches
tooling.

**Self-test.** `tests/lockfile-guard/run-tests.sh` runs the shared script and
the guard's drift steps (extracted from the workflow by step id) against
fixture projects: good pnpm/npm/uv lockfiles must pass; duplicate keys
(including the design-system shape), YAML/JSON/TOML errors, conflict markers,
an empty file and manifest drift must each fail the right step. It then
replays the two-PR race against a local git "origin" — two lockfile edits that
each pass, merge textually clean, and produce a duplicate `tslib@2.9.1` key —
and asserts the pre-merge re-check refuses the second PR (and a conflicting
one) with a report, and passes an unrelated one. Last, it checks the
workflows' wiring: per-repo lock, re-check before merge, the shared script in
both places. Run it locally (needs
`python3`; `pnpm`, `npm` and `uv` for their cases, skipped if absent unless
`REQUIRE_ALL=1`). `lockfile-guard-selftest.yml` runs it in CI whenever the
guard or its tests change.

### The lockfile merge race

**What happened.** On 2026-11-09, Dependabot PRs #137 and #138 in
`kornsour/design-system` each edited `pnpm-lock.yaml`. Each passed the lockfile
guard — against a base that did not yet contain the other. Both auto-merged
about 35 seconds apart. Git merged the two edits textually clean, and the
result had a duplicate `tslib@2.9.1` key, which broke every later install and
CI run. Nothing caught it on `main` either: auto-merge had been enabled with
`GITHUB_TOKEN`, so the merges started no `push` workflows.

The cause is structural, not a guard bug: a PR's checks describe the PR merged
into the base *as it was when they ran*. Without "require branches to be up to
date", GitHub will merge a green PR into a base that has moved since.

**Control 1 — serialize and re-check immediately before merging**
(`dependabot-auto-merge.yml`, on by default):

1. The `auto-merge` job proceeds only once the PR's required checks have
   passed. It does not wait for them: a pending PR is re-evaluated when its CI
   completes (`workflow_run`, see above).
2. The `merge` job takes a per-repo lock: `concurrency: dependabot-auto-merge-${{ github.repository }}`,
   `cancel-in-progress: false`, so Dependabot merges in one repo happen one at
   a time. (The key includes `github.repository` because inside a reusable
   workflow `github.workflow`/`github.ref` resolve in the caller.)
3. Inside the lock it fetches the **current** base tip, merges the PR head
   into it locally and runs the strict lockfile checks on the result
   (`lockfile-check.sh premerge`).
4. Pass: `gh pr merge --match-head-commit <sha>` — exactly the commit checked.
   Fail (duplicate key, parse error, conflict): no merge, the job fails, and
   the workflow comments on the PR explaining why; `@dependabot rebase`
   regenerates the lockfile on top of the new base and the next run re-checks.

The second PR of an #137/#138 pair now waits for the first to merge, sees it in
the base, and is refused instead of merged. GitHub keeps at most one *pending*
run per concurrency group, so if three PRs queue within one merge's few
seconds the oldest pending one is cancelled — its PR just stays open (re-run
the workflow or `@dependabot rebase`). That is fail-safe: nothing unchecked
merges. An older version of this workflow may have left GitHub auto-merge
enabled on open PRs; the new one disables it when it runs, so GitHub cannot
merge outside the lock.

**Control 2 — a push-to-`main` backstop.** For anything that lands without the
lock (a human merge, a non-Dependabot PR, a cancelled run that someone merged
by hand), run only the strict checks on every push to the default branch:

```yaml
# .github/workflows/lockfile-backstop.yml in a consuming repo
# (or just add `push: branches: [main]` to the existing lockfile.yml caller)
name: Lockfile backstop
on:
  push:
    branches: [main]
jobs:
  lockfile:
    uses: lurking-walrus/gh-automation/.github/workflows/lockfile-guard.yml@v1
    with:
      strict-only: true     # strict parse only: seconds, no installs
```

It turns `main` red the moment a corrupted lockfile lands instead of when the
next unrelated PR's install fails. **It only runs if the merge was made by a
real identity**: merges made (or auto-merge enabled) with `GITHUB_TOKEN` start
no workflows. So the auto-merge caller must pass `AUTOMATION_APP_PRIVATE_KEY`
(a *Dependabot* secret; see [the automation App](#lurking-walrus-the-automation-app))
and should set `require-token: true`. Without it the workflow logs a warning on
every run saying the backstop will not fire.

**Cost.** The pre-merge re-check and the backstop are each a strict parse —
seconds, no `node_modules`, no CI rerun. The only added wait is the
`auto-merge` job idling while the PR's own CI runs (free on public repos and on
the self-hosted fleet). Neither control reruns any PR's full CI.

**Rejected alternatives.**

- *Require branches to be up to date* (`strict_required_status_checks_policy`)
  closes the race by forcing every PR to be rebased onto the latest base and
  fully re-run before merge. With N open Dependabot PRs that is O(N²) CI runs —
  each merge invalidates the other N−1, which must all rebase and rerun — on a
  week where Dependabot opens a dozen PRs at once. The pre-merge re-check gets
  the property that matters (the lockfile of *base + PR* is valid) for seconds
  per merge.
- *Merge queues* would serialize merges natively, but are not available for
  private repositories on every plan (historically they needed GitHub
  Enterprise Cloud) — **check your plan** before relying on one. They also
  rerun the full required checks per queued PR. If a repo does use one, add
  `merge_group` to the lockfile-guard caller.

### `license-check.yml`
Checks every production dependency's license against the "Dependency
licenses" table of the org licensing policy (terms pack `terms-v0.1.2`,
`docs/legal/licensing-policy.md`). It reads the lockfile through the package
manager's own listing: no third-party action, no token beyond the default
read, and nothing that needs GitHub's paid dependency review on private
repositories (lurking-walrus/infra#24, item 3).

For a pnpm repository it runs `pnpm install --frozen-lockfile --prod
--ignore-scripts` (no install scripts run) and `pnpm licenses list -r --json
--prod` (every workspace package; `-r` where there is a
`pnpm-workspace.yaml`), both with `--config.node-linker=isolated`
for this job only, then
[`scripts/license-check/license_check.py`](scripts/license-check/license_check.py)
sorts each package version into the policy's rows:

| Row | Licenses | Result |
| --- | --- | --- |
| Allowed | MIT, Apache-2.0, BSD-2-Clause, BSD-3-Clause, ISC, 0BSD, Zlib, Python-2.0, Unlicense, CC0-1.0, BlueOak-1.0.0 | passes |
| Allowed by name, own terms | `@anthropic-ai/claude-agent-sdk` and its platform packages (`@anthropic-ai/claude-agent-sdk-<platform>`), only in their custom-terms form ("SEE LICENSE IN ...", which pnpm lists as `Unknown`) | passes |
| Review first | MPL-2.0, LGPL-2.1, LGPL-3.0, EPL-2.0, CC-BY-4.0 (content only) | passes; listed in the job summary so the PR can name them |
| Owner sign-off | GPL-2.0, GPL-3.0, AGPL-3.0, SSPL, BUSL, Commons Clause, any non-commercial or unknown license | **fails**, naming the package, version and license |

Only the allowed row is "use freely", so a license the table does not name
(for example BSL-1.0) is treated as unknown and fails until the owner signs it
off. BlueOak-1.0.0 and the Claude Agent SDK's own terms were added by the
owner on 2026-12-16 (lurking-walrus/infra#24). SPDX expressions are read as SPDX defines them: `A OR B` takes
the better row, `A AND B` the worse, `A WITH <exception>` keeps A's row for a
known exception, and `-only`, `-or-later` and `+` name the same family as the
policy's bare name. Changing the table is the owner's step: edit the policy,
then this script.

```yaml
# .github/workflows/license-check.yml in a consuming repo
name: License check
on:
  pull_request:
  push:
    branches: [main]
permissions:
  contents: read
concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true
jobs:
  licenses:
    uses: lurking-walrus/gh-automation/.github/workflows/license-check.yml@<sha>
    # with:                     # all optional
    #   working-directory: "."  # where pnpm-lock.yaml lives
    #   exceptions-file: .github/license-exceptions.json
    #   node-version: "24"
    #   pnpm-version: ""        # default: package.json packageManager pin, else 10
    #   report-only: false      # true = report findings, never fail on them
```

Check context: **`licenses / check`**. Add it to a repository's required
checks only after its first run is green (or its failures are signed off).

**Complete or failing.** The listing is compared with the production packages
in `pnpm-lock.yaml`, leaving out optional packages of other platforms and
what only an optional peer brings in, and with every package the install put in
`node_modules/.pnpm`, which includes those optional peers. pnpm can drop a
package from its listing; the job reads that one from its installed manifest.
If one still cannot be checked, the job fails and names it. This needs lockfile
version 9.

**Report-only.** `report-only: true` writes the same findings to the job
summary and as warning annotations, but passes when a dependency needs owner
sign-off. Use it where a failing check would block merges before the owner
has decided the findings: on a private repository merge-when-green
(`auto-merge-reusable.yml`) treats every failing check as blocking, required
or not, and a template passes its callers on to every repository made from
it. A malformed exceptions file, a failed install or an incomplete listing
still fails.

**Owner-approved exceptions** live in the calling repository, in
`.github/license-exceptions.json`. Only the owner adds one, in a PR:

```json
{
  "exceptions": [
    {
      "package": "some-lib",
      "version": "1.2.3",
      "license": "GPL-3.0-only",
      "approved_by": "kornsour",
      "date": "2026-12-08",
      "reason": "Used by a build script only; never shipped"
    }
  ]
}
```

`license` must equal what the job reports for that package, so a license
change brings it back for review; `version` is optional. A malformed file
fails the job, an exception that matches nothing is named as unused, and on a
pull request every entry that is not on the base branch gets a warning, so a
new sign-off is visible before it merges.

**Not yet covered.** Python (`uv.lock`), Go (`go.mod`), npm
(`package-lock.json`), yarn, and pnpm lockfiles below the working directory.
The job names any of these it finds in the summary. A repository with no
`pnpm-lock.yaml` in the working directory passes with a warning that nothing
was checked. Python would need license metadata read from the synced
environment (classifiers and free-text `License` fields map poorly to SPDX),
and Go modules carry no license metadata at all, so both need more than the
package manager offers.

**Self-test.** `tests/license-check/run-tests.sh` runs the script against
every row, SPDX expressions, exceptions (pinned, stale, malformed, added in a
PR) and odd pnpm output, then runs the workflow's own steps (extracted by step
id) against a fixture pnpm project whose dependencies are local directories,
so no registry is needed. `license-check-selftest.yml` runs it in CI.

### `aws.yml`
The org's one path for a workflow to act in AWS (deploys, migrations, one-off
jobs), from public and private repositories alike. Reads and investigation are
not done here: agents do those from the private `lurking-walrus/infra`
repository, whose logs are private. The design and how to add a role are in
infra's `infra/aws-app-roles/README.md`.

```yaml
# .github/workflows/deploy.yml in a consuming repo
name: Deploy
on:
  push:
    branches: [main]
  workflow_dispatch:
jobs:
  deploy:
    uses: lurking-walrus/gh-automation/.github/workflows/aws.yml@v1
    permissions:
      contents: read
      id-token: write
    with:
      environment: production     # main-only GitHub environment
      node-version: "24"          # optional: Node + pnpm install first
      run: pnpm sst deploy --stage production
```

What it enforces:

- **Main and three events only.** A `guard` job fails the run unless the ref is
  `refs/heads/main` and the event is `push`, `workflow_dispatch` or `schedule`.
  It runs before the job that can request an OIDC token, so pull requests,
  `pull_request_target`, comments and `workflow_run` never reach AWS.
- **The role comes from the environment.** On a private repository it can be
  the variable `AWS_ROLE_ARN` on the caller's GitHub environment. On a public
  repository it must be a secret named in `role-arn-secret`, because a
  variable's value prints in the log; the run fails before anything prints if
  a public repository sets the variable. Nothing account-specific is written
  into a workflow file, and the ARN and the account id are masked in logs.
- **Only named settings reach the log.** `secret-env` and `var-env` values are
  read one name at a time, so the log never lists the caller's other variables
  or the names of its other secrets. A named variable's value is visible, as
  variables always are; put anything sensitive in a secret.
- **Roles trust this file, not the repository.** Each role in infra pins
  `job_workflow_ref` to `lurking-walrus/gh-automation/.github/workflows/aws.yml@refs/tags/v1`,
  so only this workflow, with its guard, can assume it. A change to the guard
  is a change to every role's real policy: review it that way.
- **Secret answers are withheld.** The `run` step passes the command's output
  through line by line until a line carries a Lambda environment
  (`"Variables"`), a Secrets Manager value (`"SecretString"`,
  `"SecretBinary"`), an SSM `"SecureString"` or a PEM private key. That line
  and the rest are withheld and the run fails, so a deploy that printed a
  secret never passes quietly. Narrow AWS calls with `--query` and
  `--output text` so this never fires. stderr is merged into stdout.
- **Public logs stay public.** On a public repository, anything else the
  command prints is readable by anyone. Run commands that print deploy
  results, not data.

`run` is executed as written with the role's credentials, so never build it
from event data such as titles, branch names or comment bodies.

**Self-test.** `tests/aws-guard/run-tests.sh` runs the guard step's own script
with every allowed and refused ref, event and environment name, and checks that
the job that asks AWS for credentials needs the guard and that the guard job
holds no token permissions. It also runs the `run` step's own script against
clean output, failing commands and each kind of secret answer, and checks that
the status is kept and no secret reaches the output.
`aws-guard-selftest.yml` runs it on every change to
`aws.yml`.

A deploy that needs more than Node asks for it by input:

| Input | What it does |
| --- | --- |
| `role-arn-secret` | Name of a caller secret holding the role ARN, required on a public repository, and on a private one read when the environment has no `AWS_ROLE_ARN` variable. Needs `secrets: inherit`. |
| `python-version`, `uv` | Set up Python and uv. |
| `opentofu-version` | Set up OpenTofu (`latest` or a version), without the output wrapper. |
| `secret-env`, `var-env` | Caller secrets and variables, by name, exported to `run`'s environment, at most 10 of each. `NAME?` may be empty; any other empty name fails the run before `run` starts. Names starting `GITHUB_`, `ACTIONS_`, `RUNNER_` or `AWS_`, and shell or loader names such as `PATH` or `LD_PRELOAD`, are refused. |

```yaml
jobs:
  deploy:
    uses: lurking-walrus/gh-automation/.github/workflows/aws.yml@v1
    permissions:
      contents: read
      id-token: write
    secrets: inherit
    with:
      environment: production
      region: us-west-2
      role-arn-secret: AWS_DEPLOY_ROLE_ARN
      python-version: "3.14"
      uv: true
      opentofu-version: latest
      secret-env: TF_VAR_WHISKER_SECRET_ARN TF_STATE_BUCKET TF_VAR_ALARM_EMAIL?
      run: bash scripts/deploy.sh
```

### `python-ci.yml`
Standardized Python CI for `python-template`-derived repos: ruff lint + format
check, pyright type-check, and pytest — all in **one job** to keep billed
Actions minutes low. Installs only the given extras (default `dev`), so heavy
runtime frameworks never download in CI. Call it:

```yaml
# .github/workflows/ci.yml in a consuming repo
name: CI
on:
  pull_request:
  push:
    branches: [main]
concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true
jobs:
  ci:
    uses: lurking-walrus/gh-automation/.github/workflows/python-ci.yml@v1
    with:
      python-version: "3.14"   # optional
      extras: "dev"            # optional
```

Required-check context: **`ci / Lint, type-check & test`**.

## Per-repo pieces (not centralizable on a personal account)

A reusable workflow centralizes the *logic*, but each consuming repo still needs,
per GitHub's personal-account model:

- the caller workflow files (`.github/workflows/dependabot-auto-merge.yml`,
  `.github/workflows/lockfile.yml`)
- `.github/dependabot.yml`
- `allow_auto_merge` enabled on the repo
- access to the automation App's org Dependabot secret
  `AUTOMATION_APP_PRIVATE_KEY` and org variable `AUTOMATION_APP_CLIENT_ID`
  (both visible to all org repositories today; see
  [the automation App](#lurking-walrus-the-automation-app))
- a **repository ruleset** with the required status checks (matched to that
  repo's own CI check names + `lockfile / integrity`)

`scripts/rollout.sh` stamps all of those onto a repo idempotently. Run it from
the root of a checked-out consuming repo:

```bash
# From a template-derived repo using the reusable ci.yml (four CI jobs):
/path/to/gh-automation/scripts/rollout.sh --checks \
  "ci / Lint & format (Biome),ci / Type check,ci / Unit tests (Vitest),ci / Build,lockfile / integrity"

# From a repo with its own single-job CI (job id `ci`):
/path/to/gh-automation/scripts/rollout.sh --checks "ci,lockfile / integrity"
```

The `--checks` contexts **must** match the consuming repo's actual CI check
names — that's the one thing the script can't infer. It writes the workflow
files and a `.github/dependabot.yml` (with ecosystems detected from the repo's
manifests) only when they're absent — commit those via a PR — then applies the
`allow_auto_merge` and ruleset settings directly through the API. Re-running is
safe: existing files are skipped and an existing ruleset of the same name is
left untouched. Requires `gh` (authenticated) and `jq`; pass `--dry-run` to
preview. The `uses:` lines name the repository the script itself was checked
out from (its `origin`), so a fork stamps its own name; `--source owner/repo`
overrides. Run `rollout.sh --help` for all flags.
