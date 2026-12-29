#!/usr/bin/env bash
#
# check-migrations.sh
#
# Fails a pull request whose new migrations destroy data, or cannot be read,
# unless it is labelled. sql-destructive.py does the reading.
# Run from the root of the repository to check, with full history.
#
#   BASE_REF    the pull request's base branch
#   MIGRATIONS  git pathspec of the migration files, e.g. drizzle/*.sql
#   ALLOWED     "true" when the destructive-migration label is on the PR

set -euo pipefail

git fetch --no-tags --quiet origin "+refs/heads/${BASE_REF}:refs/remotes/origin/${BASE_REF}"
# -z, so a name git would otherwise quote is still the file's real name. The
# list goes through a file: a failing git diff must fail the check.
list="$(mktemp)"
trap 'rm -f "$list"' EXIT
git diff -z --name-only --no-renames --diff-filter=A "origin/${BASE_REF}...HEAD" -- "$MIGRATIONS" >"$list"
if [ ! -s "$list" ]; then
	echo "This pull request adds no migration under ${MIGRATIONS}."
	exit 0
fi

scanner="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sql-destructive.py"
level=error
if [ "${ALLOWED:-false}" = true ]; then level=warning; fi
found=0
while IFS= read -r -d '' file; do
	status=0
	hits="$(python3 -I "$scanner" "$file")" || status=$?
	if [ "$status" -ne 0 ]; then
		# Unread is not safe.
		found=1
		echo "::${level} file=${file},title=Migration could not be checked::${file} could not be read as SQL (${hits:-the scanner failed}), so it needs review."
	elif [ -n "$hits" ]; then
		found=1
		echo "::${level} file=${file},title=Destructive migration::${file} contains ${hits}."
	else
		echo "${file}: no destructive statement."
	fi
done <"$list"

if [ "$found" -eq 0 ]; then
	exit 0
fi
if [ "${ALLOWED:-false}" = true ]; then
	echo "::warning title=Destructive migration approved::The destructive-migration label is on this pull request, so the statements above will run against production on the next deploy."
	exit 0
fi
echo "::error title=Destructive migration needs review::A new migration drops, truncates, deletes or retypes data, or could not be read. It would run against production on the next automatic deploy, and a rollback does not undo it. After someone has checked that it is safe, add the destructive-migration label to this pull request to let it through."
exit 1
