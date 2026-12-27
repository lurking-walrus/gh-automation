#!/usr/bin/env bash
#
# check-guarded-steps.sh
#
# Fails when a workflow line runs a deploy command without the log guard. Run
# from the root of the repository to check.
#
# The built-in pattern covers SST (deploy, unlock, remove, refresh, secret set,
# load and remove) and the database deploy scripts. `sst secret list` is left to
# check-deploy-logs.sh: its output has to be captured, not passed through.
#
# EXTRA_DEPLOY_PATTERN (an extended regular expression) adds a repository's own
# deploy commands; it can only add to the built-in pattern, never replace it.

set -euo pipefail

pattern='(pnpm|npx|bunx)[[:space:]]+(exec[[:space:]]+)?sst[[:space:]]+(deploy|unlock|remove|refresh|secret[[:space:]]+(set|load|remove))([^-a-zA-Z0-9]|$)|db-deploy\.sh|pnpm[[:space:]]+(run[[:space:]]+)?db:deploy'

extra="${EXTRA_DEPLOY_PATTERN:-}"
if [ -n "$extra" ]; then
	# grep exits 2 on a bad expression. Without this check a typo would match
	# nothing and every step would pass.
	status=0
	printf '\n' | grep -E -- "$extra" >/dev/null 2>&1 || status=$?
	if [ "$status" -gt 1 ]; then
		echo "::error::extra-deploy-pattern is not a valid extended regular expression."
		exit 1
	fi
	pattern="$pattern|$extra"
fi

shopt -s nullglob
files=(.github/workflows/*.yml .github/workflows/*.yaml)
if [ "${#files[@]}" -eq 0 ]; then
	echo "No workflows to check."
	exit 0
fi

status=0
matches="$(grep -HnE -- "$pattern" "${files[@]}")" || status=$?
if [ "$status" -gt 1 ]; then
	echo "::error::Could not search the workflows."
	exit 1
fi

# Guarded lines and comment lines are fine.
hits="$(printf '%s' "$matches" |
	grep -vE 'guard-deploy-log\.sh|\$\{?GUARD_DEPLOY_LOG' |
	grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)"

if [ -z "$hits" ]; then
	echo "Every deploy step runs through the log guard."
	exit 0
fi
while IFS=: read -r file line _; do
	echo "::error file=${file},line=${line},title=Deploy step without the log guard::Run this step as \"\$GUARD_DEPLOY_LOG\" <command> (action actions/guard-deploy-log), so output that carries a secret is withheld and fails the deploy."
done <<<"$hits"
exit 1
