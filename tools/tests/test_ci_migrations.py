#!/usr/bin/env python3
"""The "apply migrations" step of ci.yml, run for real against planted migrations.

Needs a throwaway Postgres (DATABASE_URL, ending in /postgres), `docker exec`
reaching its psql (PG_CONTAINER), and a node_modules directory holding
drizzle-orm, drizzle-kit and pg (FIXTURE_NODE_MODULES). ci-migrations.yml
provides all three. Without them only the workflow checks run.
"""
import hashlib
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text())
INPUTS = WORKFLOW[True]["workflow_call"]["inputs"]  # PyYAML reads `on:` as True
JOB = WORKFLOW["jobs"]["migration-check"]
STEP = "Apply the migrations to a throwaway database"
# The step's script is kept in two places. Change both, then this hash in both.
SCRIPT_SHA256 = "13c781f0823aee8fafececfc0ddd5136af29758d0915db5759792faed558d0c1"
READY = all(os.environ.get(v) for v in ("DATABASE_URL", "PG_CONTAINER", "FIXTURE_NODE_MODULES"))


def step(name):
    return next((s for s in JOB["steps"] if s.get("name") == name), None)


def runs_on(private, labels, apply=True, self_hosted=""):
    """Evaluate the job's runs-on. Python's `and`/`or` return values as GitHub's `&&`/`||` do."""
    expression = JOB["runs-on"].removeprefix("${{").removesuffix("}}").strip()
    for name, python in (("vars.USE_SELF_HOSTED_RUNNER", "self_hosted"),
                         ("github.event.repository.private", "private"),
                         ("inputs.apply-migrations", "apply"),
                         ("inputs.service-runner-labels", "labels"),
                         ("&&", "and"), ("||", "or")):
        expression = expression.replace(name, python)
    return eval(expression, {"fromJSON": json.loads, "startsWith": str.startswith, "endsWith": str.endswith},
                {"private": private, "labels": labels, "apply": apply, "self_hosted": self_hosted})


USUAL = ["self-hosted", "Linux"]
HOSTED = ["ubuntu-latest"]
LABELS = '["self-hosted","Linux","example"]'


class Workflow(unittest.TestCase):
    def test_off_unless_a_caller_asks(self):
        self.assertIs(INPUTS["apply-migrations"]["default"], False)
        self.assertEqual(INPUTS["seed-file"]["default"], "")
        self.assertEqual(INPUTS["service-runner-labels"]["default"], "")
        self.assertIn("inputs.apply-migrations &&", JOB["services"]["postgres"]["image"])
        for s in JOB["steps"]:
            if s.get("name") != "Require a migration when schema.ts changes" and "checkout@" not in s.get("uses", ""):
                self.assertEqual(s["if"], "${{ inputs.apply-migrations }}", s)

    def test_the_check_keeps_its_name_and_no_input_can_skip_it(self):
        self.assertEqual(JOB["name"], "DB migration check")
        self.assertEqual(JOB["if"], "${{ inputs.migration-check && github.event_name == 'pull_request' }}")
        self.assertNotIn("needs", JOB)

    def test_the_job_holds_no_secret_and_only_read_permission(self):
        self.assertNotIn("secrets.", yaml.safe_dump(JOB))
        self.assertEqual(JOB["permissions"], {"contents": "read"})
        checkout = next(s for s in JOB["steps"] if s.get("uses", "").startswith("actions/checkout@"))
        self.assertEqual(checkout["with"]["persist-credentials"], "${{ !inputs.apply-migrations }}")

    def test_a_public_repository_never_reaches_a_self_hosted_runner(self):
        for labels in ("", LABELS, '["self-hosted"]', "nonsense"):
            for apply in (True, False):
                self.assertEqual(runs_on(False, labels, apply), HOSTED)

    def test_runner_labels_in_a_private_repository(self):
        self.assertEqual(runs_on(True, LABELS), json.loads(LABELS))
        self.assertEqual(runs_on(True, LABELS, apply=False), USUAL)
        self.assertEqual(runs_on(True, LABELS, self_hosted="false"), HOSTED)
        for empty_or_not_a_list in ("", "example", "[self-hosted]", "self-hosted,Linux", "[]", '{"a":"b"}'):
            self.assertEqual(runs_on(True, empty_or_not_a_list), USUAL, empty_or_not_a_list)

    def check_labels(self, value):
        return subprocess.run(["bash", "-c", step("Check service-runner-labels")["run"]],
                              env=dict(os.environ, LABELS=value), capture_output=True, text=True, timeout=60)

    def test_a_malformed_value_fails_with_a_message(self):
        for good in ("", LABELS):
            self.assertEqual(self.check_labels(good).returncode, 0, good)
        for bad in ("example", "[self-hosted]", "[]", '["a" "b"]', '[""]', '{"a":"b"}'):
            result = self.check_labels(bad)
            self.assertEqual(result.returncode, 1, bad)
            self.assertIn("service-runner-labels must be a JSON list", result.stdout)

    def test_the_script_matches_its_other_copy(self):
        self.assertEqual(hashlib.sha256(step(STEP)["run"].encode()).hexdigest(), SCRIPT_SHA256)


TABLE = 'CREATE TABLE "item" (\n\t"id" text PRIMARY KEY NOT NULL,\n\t"name" text\n);\n'
COLUMN = 'ALTER TABLE "item" ADD COLUMN "size" integer;\n'
TRIGGER = """CREATE FUNCTION touch() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
--> statement-breakpoint
CREATE TRIGGER item_touch BEFORE UPDATE ON "item" FOR EACH ROW EXECUTE FUNCTION touch();
"""


def schema(*extra, name='text("name")'):
    columns = "".join(f"\t{c},\n" for c in ('id: text("id").primaryKey()', f"name: {name}", *extra))
    return (
        'import { integer, pgTable, text } from "drizzle-orm/pg-core";\n'
        f'export const item = pgTable("item", {{\n{columns}}});\n'
    )


SIZE = 'size: integer("size")'


@unittest.skipUnless(READY, "needs a scratch Postgres and node_modules")
class Migrations(unittest.TestCase):
    def app(self, base, head, seed=None, head_seed=None):
        """A repository whose HEAD merges `head` onto `base`, as a pull request's checkout does."""
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name, "repo")
        self.runner_temp = Path(tmp.name, "runner")
        self.runner_temp.mkdir()
        self.repo.mkdir()
        self.git("init", "-qb", "main")
        self.write("package.json", '{"private":true,"type":"module"}')
        self.write(".gitignore", "node_modules\n")
        self.write("drizzle.config.ts",
                   'export default { schema: "./src/db/schema.ts", out: "./drizzle", dialect: "postgresql" };\n')
        self.commit_state(base, seed)
        self.git("checkout", "-qb", "pr")
        self.commit_state(head, head_seed if head_seed is not None else seed)
        self.git("checkout", "-q", "main")
        self.git("merge", "-q", "--no-ff", "-m", "merge", "pr")
        os.symlink(os.environ["FIXTURE_NODE_MODULES"], self.repo / "node_modules")

    def git(self, *args):
        subprocess.run(["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t", *args], check=True)

    def write(self, path, text):
        file = self.repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def commit_state(self, state, seed):
        entries = []
        for index, (tag, when, sql) in enumerate(state["migrations"]):
            self.write(f"drizzle/{tag}.sql", sql)
            entries.append({"idx": index, "version": "7", "when": when, "tag": tag, "breakpoints": True})
        self.write("drizzle/meta/_journal.json",
                   json.dumps({"version": "7", "dialect": "postgresql", "entries": entries}))
        self.write("src/db/schema.ts", state["schema"])
        if seed is not None:
            self.write("seed.sql", seed)
        self.git("add", "-A")
        self.git("commit", "-qm", "state", "--allow-empty")

    def check(self, seed_file=""):
        env = dict(os.environ, SEED_FILE=seed_file, SCHEMA="src/db/schema.ts", CONFIG="drizzle.config.ts", MIGRATIONS="drizzle",
                   RUNNER_TEMP=str(self.runner_temp))
        result = subprocess.run(["bash", "-c", step(STEP)["run"]], cwd=self.repo, env=env,
                                capture_output=True, text=True, timeout=240)
        return result.returncode, result.stdout + result.stderr

    def assertPasses(self, **kw):
        code, out = self.check(**kw)
        self.assertEqual(code, 0, out)

    def assertFails(self, text, **kw):
        code, out = self.check(**kw)
        self.assertNotEqual(code, 0, out)
        self.assertIn(text, out)

    base = {"migrations": [("0000_init", 1000, TABLE)], "schema": schema()}

    def head(self, sql, *extra, when=2000, **kw):
        return {"migrations": [*self.base["migrations"], ("0001_next", when, sql)], "schema": schema(*extra, **kw)}

    def test_a_good_migration_passes_twice(self):
        self.app(self.base, self.head(COLUMN, SIZE))
        self.assertPasses()
        self.assertPasses()  # the databases are made afresh

    def test_broken_sql(self):
        self.app(self.base, self.head('ALTER TABLE "nope" ADD COLUMN "size" integer;', SIZE))
        self.assertFails('relation "nope" does not exist')

    def test_a_failure_only_existing_rows_cause(self):
        sql = COLUMN.replace("integer", "integer NOT NULL")
        head = self.head(sql, SIZE + ".notNull()")
        self.app(self.base, head)
        self.assertPasses()  # from empty there is nothing to violate
        seed = "INSERT INTO item (id) VALUES ('a');\n"
        self.app(self.base, head, seed=seed, head_seed="INSERT INTO item (id, size) VALUES ('a', 1);\n")
        self.assertFails('column "size" of relation "item" contains null values', seed_file="seed.sql")

    def test_a_seed_the_pull_request_left_stale(self):
        self.app(self.base, self.head('ALTER TABLE "item" DROP COLUMN "name";', name='text("name")'),
                 seed="INSERT INTO item (id, name) VALUES ('a', 'b');\n")
        self.assertFails('column "name" of relation "item" does not exist', seed_file="seed.sql")

    def test_a_missing_seed_file(self):
        self.app(self.base, self.base)
        self.assertFails("seed.sql", seed_file="seed.sql")

    def test_sql_that_disagrees_with_the_schema(self):
        self.app(self.base, self.head(COLUMN.replace("integer", "bigint"), SIZE))
        self.assertFails("column|public.item|size|bigint")

    def test_an_index_the_schema_lacks(self):
        self.app(self.base, self.head('CREATE INDEX "item_name" ON "item" ("name");'))
        self.assertFails("item_name")

    def test_an_edit_to_a_merged_migration(self):
        edited = TABLE.replace('"name" text', '"name" text,\n\t"size" integer')
        self.app(self.base, {"migrations": [("0000_init", 1000, edited)], "schema": schema(SIZE)})
        self.assertFails("database that already had the base branch's migrations")

    def test_a_migration_older_than_one_already_merged(self):
        # Drizzle skips it silently on a database that has the newer one.
        self.app(self.base, self.head(COLUMN, SIZE, when=500))
        self.assertFails("1 of 2 migrations")

    def test_what_a_schema_cannot_declare_is_not_compared(self):
        self.app(self.base, self.head(TRIGGER))
        self.assertPasses()

    def test_the_pull_request_that_adds_the_first_migration(self):
        self.app({"migrations": [], "schema": "export {};\n"}, self.base)
        self.assertPasses()


if __name__ == "__main__":
    unittest.main()
