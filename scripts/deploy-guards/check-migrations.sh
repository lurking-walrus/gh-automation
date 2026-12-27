#!/usr/bin/env bash
#
# check-migrations.sh
#
# Fails a pull request whose new migrations destroy data, unless it is labelled.
# Run from the root of the repository to check, with full history.
#
#   BASE_REF    the pull request's base branch
#   MIGRATIONS  git pathspec of the migration files, e.g. drizzle/*.sql
#   ALLOWED     "true" when the destructive-migration label is on the PR

set -euo pipefail

git fetch --no-tags --quiet origin "+refs/heads/${BASE_REF}:refs/remotes/origin/${BASE_REF}"
added="$(git diff --name-only --no-renames --diff-filter=A "origin/${BASE_REF}...HEAD" -- "$MIGRATIONS")"
if [ -z "$added" ]; then
	echo "This pull request adds no migration under ${MIGRATIONS}."
	exit 0
fi

pattern='DROP[[:space:]]+TABLE|DROP[[:space:]]+COLUMN|DROP[[:space:]]+SCHEMA|(^|[^[:alnum:]_])TRUNCATE([^[:alnum:]_]|$)|ALTER[[:space:]]+COLUMN[[:space:]]+[^[:space:]]+[[:space:]]+(SET[[:space:]]+DATA[[:space:]]+)?TYPE([^[:alnum:]_]|$)|DELETE[[:space:]]+FROM'
level=error
if [ "${ALLOWED:-false}" = true ]; then level=warning; fi
found=0
while IFS= read -r file; do
	hits="$(sed 's/--.*$//' "$file" | tr '\r\n\t' '   ' | grep -Eio "$pattern" | sed -E 's/^[^[:alpha:]]+|[^[:alpha:]]+$//g; s/[[:space:]]+/ /g' | tr '[:lower:]' '[:upper:]' | sort -u | paste -sd ';' - | sed 's/;/; /g' || true)"
	if [ -n "$hits" ]; then
		found=1
		echo "::${level} file=${file},title=Destructive migration::${file} contains ${hits}."
	else
		echo "${file}: no destructive statement."
	fi
done <<<"$added"

if [ "$found" -eq 0 ]; then
	exit 0
fi
if [ "${ALLOWED:-false}" = true ]; then
	echo "::warning title=Destructive migration approved::The destructive-migration label is on this pull request, so the statements above will run against production on the next deploy."
	exit 0
fi
echo "::error title=Destructive migration needs review::A new migration drops, truncates, deletes or retypes data. It would run against production on the next automatic deploy, and a rollback does not undo it. After someone has checked that it is safe, add the destructive-migration label to this pull request to let it through."
exit 1
